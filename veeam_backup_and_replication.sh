#!/usr/bin/env bash
# Veeam Backup & Replication 13.2 -> InfluxDB 2.x / Grafana (Flux)
# API contract: 1.3-rev3. Community project; https://jorgedelacruz.uk/
# Edit the Configuration block below, as in the original collector.
set -Eeuo pipefail
umask 077

log() { printf '%s\n' "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

# Preserve optional environment overrides while keeping simple inline settings.
declare -A config_environment=()
for name in veeamInfluxDBURL veeamInfluxDBPort veeamInfluxDBBucket veeamInfluxDBToken \
    veeamInfluxDBOrg veeamUsername veeamPassword veeamBackupServer veeamBackupPort \
    veeamBackupProtocol veeamAPIVersion veeamJobSessions veeamRestorePoints \
    veeamPageSize veeamInfluxBatchSize veeamVerifyTLS veeamCACert veeamDryRun \
    veeamAuthMode veeamClientId veeamClientSecret veeamSessionIdentityTags; do
    if [[ -v $name ]]; then config_environment["$name"]=${!name}; fi
done

## Configuration — edit these values just as before.
veeamInfluxDBURL="http://YOURINFLUXSERVERIP"
veeamInfluxDBPort="8086" # Empty when the URL already includes a port.
veeamInfluxDBBucket="veeam" # Keep your existing bucket name.
veeamInfluxDBToken="TOKEN"
veeamInfluxDBOrg="ORG NAME"

veeamJobSessions="1000" # Most recent sessions; 0 = all.
veeamUsername="YOURVBRUSER"
veeamPassword="YOURVBRPASSWORD"
veeamBackupServer="YOURVBRAPIPORT" # VBR hostname/IP, e.g. veeam-vbr
veeamBackupPort="9419"
veeamAPIVersion="1.3-rev3"

# Choose password (default) or app. Password mode ignores the app settings.
veeamAuthMode="password"
veeamClientId="" # Application registration client ID, including its urn: prefix.
veeamClientSecret=""

veeamRestorePoints="1000" # Most recent restore points; 0 = all.
veeamPageSize="200"
veeamInfluxBatchSize="5000"
veeamVerifyTLS="false" # Original self-signed-server behavior; true verifies TLS.
veeamCACert="" # Optional Veeam CA bundle when veeamVerifyTLS=true.
veeamBackupProtocol="https"
veeamDryRun="false"
veeamSessionIdentityTags="false" # Preserve existing session series in your bucket.
## End Configuration

for name in "${!config_environment[@]}"; do printf -v "$name" '%s' "${config_environment[$name]}"; done
unset config_environment
if [[ -n ${VEEAM_CONFIG_FILE:-} ]]; then
    [[ -r $VEEAM_CONFIG_FILE ]] || die "Cannot read VEEAM_CONFIG_FILE."
    # This is a trusted local shell configuration, never API-supplied content.
    # shellcheck source=/dev/null
    source "$VEEAM_CONFIG_FILE"
fi

check_api=false
for argument in "$@"; do
    case $argument in
        --check-api) check_api=true ;;
        --dry-run) veeamDryRun=true ;;
        --help) printf 'Usage: %s [--dry-run] [--check-api]\n' "$0"; exit 0 ;;
        *) die "Unknown option: $argument" ;;
    esac
done

for command in curl jq date mktemp split; do
    command -v "$command" >/dev/null || die "Required command is missing: $command"
done
date -d '2000-01-01T00:00:00Z' +%s >/dev/null 2>&1 || die "GNU date is required."
for name in veeamPageSize veeamInfluxBatchSize veeamJobSessions veeamRestorePoints; do
    [[ ${!name} =~ ^(0|[1-9][0-9]*)$ ]] || die "$name must be a nonnegative integer."
done
((veeamPageSize > 0 && veeamInfluxBatchSize > 0)) || die "Page and batch sizes must be positive."
[[ $veeamVerifyTLS == true || $veeamVerifyTLS == false ]] || die "veeamVerifyTLS must be true or false."
[[ $veeamDryRun == true || $veeamDryRun == false ]] || die "veeamDryRun must be true or false."
[[ $veeamSessionIdentityTags == true || $veeamSessionIdentityTags == false ]] || die "veeamSessionIdentityTags must be true or false."
[[ $veeamBackupProtocol == https || $veeamBackupProtocol == http ]] || die "Invalid Veeam protocol."
[[ -n $veeamBackupServer && $veeamBackupServer != YOURVBRSERVER && $veeamBackupServer != YOURVBRAPIPORT ]] || die "Configure the Veeam server first."
case $veeamAuthMode in
    password)
        [[ -n $veeamUsername && -n $veeamPassword && $veeamUsername != YOURVBRUSER && $veeamPassword != YOURVBRPASSWORD ]] || die "Configure veeamUsername and veeamPassword."
        ;;
    app)
        [[ -n $veeamClientId && -n $veeamClientSecret ]] || die "Configure veeamClientId and veeamClientSecret."
        ;;
    *) die 'veeamAuthMode must be password or app.' ;;
esac
if [[ $veeamDryRun != true && $check_api != true ]]; then
    [[ $veeamInfluxDBURL != *YOURINFLUXSERVERIP* && $veeamInfluxDBToken != TOKEN && $veeamInfluxDBOrg != 'ORG NAME' ]] || die "Configure the InfluxDB URL, token and organization first."
    [[ $veeamInfluxDBURL == http://* || $veeamInfluxDBURL == https://* ]] || die "InfluxDB URL must start with http:// or https://."
fi

temp_dir=$(mktemp -d "${TMPDIR:-/tmp}/veeam-grafana.XXXXXXXX")
trap 'rm -rf -- "$temp_dir"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# BEGIN EMBEDDED VEEAM METRICS
# Included in the script so deployment needs only this .sh file.
cat > "$temp_dir/metrics.jq" <<'VEEAM_METRICS_JQ'
# Veeam Backup & Replication 13.2 / REST API 1.3-rev3 -> InfluxDB line protocol.
# Numeric fields intentionally have no integer suffix, preserving existing field types.
# Arguments: kind, server, now; optional sessionIdentityTags (default false).
# Collection inputs are arrays; serverInfo is an object.

def first_present:
  map(select(. != null)) | if length > 0 then .[0] else null end;

def tag_value:
  (if . == null or . == "" then "None" else tostring end)
  | explode
  | map(if . == 92 then "\\\\"
        elif . == 32 or . == 10 or . == 13 then "\\ "
        elif . == 44 then "\\,"
        elif . == 61 then "\\="
        else [.] | implode end)
  | join("");

def numeric_fields:
  to_entries | map(select(.value | type == "number")
    | select(.value | isfinite)
    | "\(.key)=\(.value)") | join(",");

def line($measurement; $tags; $fields; $timestamp):
  ($fields | numeric_fields) as $values
  | select($values != "")
  | $measurement + ","
    + ({veeamVBR: $server} + $tags | to_entries
       | map("\(.key)=\(.value | tag_value)") | join(","))
    + " " + $values + " " + ($timestamp | floor | tostring);

def bytes_from_gb:
  if type == "number" and isfinite then (. * 1073741824 | round) else null end;

def session_status:
  if . == "Success" then 1
  elif . == "Warning" then 2
  elif . == "Failed" then 3
  else 0 end;

# Preserve the original collector's session series when replaying completed jobs
# into an existing bucket: jq -r produced literal "null", then awk kept only the
# first line and first sentence. Empty messages used "None" instead.
def legacy_session_message:
  (if . == null then "null" else tostring end)
  | (split("\n")[0] // "") | (split(".")[0] // "")
  | if . == "" then "None" else . end;

if $kind == "serverInfo" then
  line("veeam_vbr_info";
    {veeamVBRId: .vbrId, veeamVBRName: .name,
     veeamVBRVersion: .buildVersion, veeamDatabaseVendor: .databaseVendor,
     veeamVBRPlatform: .platform}; {vbr: 1}; $now)

elif $kind == "sessions" then
  .[]
  | ((._endTime | type) == "number") as $has_end
  | (if $has_end then ._endTime
     elif .state == "Stopped" then ._creationTime
     else $now end) as $session_end
  # A stopped session without an end time is immutable history. Use its creation
  # time for identity, but do not invent a completed duration. Invalid creation
  # timestamps are omitted instead of generating a new historical point each run.
  | select(($session_end | type) == "number")
  | line("veeam_vbr_sessions";
    ({veeamVBRSessionJobName: .name,
     veeamVBRSessiontype: .sessionType, veeamVBRSessionsJobState: .state,
     veeamVBRSessionsJobResultMessage: (.result.message | legacy_session_message)}
     + (if ($ARGS.named.sessionIdentityTags // false) == true
        then {veeamVBRSessionId: .id} else {} end));
    {veeamVBRSessionsJobResult: (.result.result | session_status),
     veeamBackupSessionsTimeDuration:
       (if ($has_end or .state != "Stopped")
          and (._creationTime | type) == "number" and $session_end >= ._creationTime
        then $session_end - ._creationTime else null end)}; $session_end)

elif $kind == "managedServers" then
  to_entries[] | .key as $index | .value
  | line("veeam_vbr_managedservers";
    {veeamVBRMSName: .name, veeamVBRMStype: .type,
     veeamVBRMSDescription: .description}; {veeamVBRMSInternalID: $index}; $now)

elif $kind == "repositories" then
  .[]
  | line("veeam_vbr_repositories";
    {veeamVBRRepoName: .name, veeamVBRRepotype: .type,
     veeamVBRMSDescription: .description,
     veeamVBRRepopath: ([.repository.path, .share.sharePath, ._state.path] | first_present),
     veeamVBRRepoPerVM: .repository.advancedSettings.perVmBackup,
     veeamVBRRepoXFS: .repository.useFastCloningOnXFSVolumes,
     veeamVBRRepoServicePoint: .account.servicePoint,
     veeamVBRRepoRegion: ([.account.regionId, .bucket.regionId] | first_present),
     veeamVBRRepoBucketName: ([.bucket.bucketName, .container.containerName] | first_present),
     veeamVBRRepoBucketFolder: ([.bucket.folderName, .container.folderName, .container.folder] | first_present),
     veeamVBRRepoBucketImmutable:
       ([.bucket.immutability.isEnabled, .container.immutability.isEnabled,
         .repository.enableGovernanceMode] | first_present)};
    {repos: 1,
     veeamVBRRepoMaxtasks: ([.repository.maxTaskCount, .maxTaskCount] | first_present),
     veeamVBRRepoBucketImmutableDays:
       ([.repository.makeRecentBackupsImmutableDays, .repository.governanceModeRetentionDays,
         .bucket.immutability.daysCount, .container.immutability.daysCount] | first_present),
     veeamVBRRepoCapacity: (._state.capacityGB | bytes_from_gb),
     veeamVBRRepoFree: (._state.freeGB | bytes_from_gb),
     veeamVBRRepoUsed: (._state.usedSpaceGB | bytes_from_gb)}; $now)

elif $kind == "proxies" then
  .[] | line("veeam_vbr_proxies";
    {veeamVBRProxyName: .name, veeamVBRProxytype: .type,
     veeamVBRProxyDescription: .description,
     veeamVBRProxyMode: .server.transportMode};
    {proxies: 1,
     veeamVBRProxyTask: ([.server.maxTaskCount, .worker.maxConcurrentTasks] | first_present)}; $now)

elif $kind == "backupObjects" then
  # The API returns one row per object/backup pair. Aggregate the same object
  # across backups before writing its legacy series, instead of overwriting
  # counts at the same collection timestamp. The collector merges repeated
  # object/backup pairs first. Missing object IDs must never merge unrelated rows.
  to_entries
  | group_by(if (.value.id | type) == "string" and (.value.id | length) > 0
             then ["id", .value.id, .value.platformName] else ["row", .key] end)[]
  | map(.value)
  | sort_by([.backupId // "", .name // "", .objectId // "", .path // ""]) as $members
  | ($members | if all(.[]; .restorePointsCount | type == "number" and isfinite)
     then map(.restorePointsCount) | add else null end) as $restore_points
  | $members[0]
  | line("veeam_vbr_backupobjects";
    {veeamVBRBobjectName: .name, veeamVBRBobjecttype: .type,
     veeamVBRBobjectPlatform: .platformName, veeamVBRBobjectviType: .viType,
     veeamVBRBobjectObjectId: ([.objectId, .computerId, .hostId, .id] | first_present),
     veeamVBRBobjectPath: .path};
    {backupobjects: 1, restorePointsCount: $restore_points}; $now)

elif $kind == "users" then
  .[] | line("veeam_vbr_users";
    {veeamVBRUserName: .name, veeamVBRUserType: .type,
     veeamVBRUserDescription: .description}; {users: 1}; $now)

elif $kind == "roles" then
  .[] | line("veeam_vbr_roles";
    {veeamVBRRoleName: .name, veeamVBRRoleDescription: .description}; {roles: 1}; $now)

elif $kind == "restorePoints" then
  .[] | line("veeam_vbr_restore_points";
    {veeamVBRRestorePointId: .id, veeamVBRRestorePointName: .name,
     veeamVBRRestorePointType: .type}; {creationTime: ._creationTime}; $now)

else error("Unsupported metric kind: " + $kind)
end
VEEAM_METRICS_JQ
# END EMBEDDED VEEAM METRICS

# Check the complete embedded program before authentication or large collections.
log "Checking metric conversion with $(jq --version)."
jq -n --arg kind serverInfo --arg server preflight --argjson now 0 \
    --argjson sessionIdentityTags "$veeamSessionIdentityTags" \
    -f "$temp_dir/metrics.jq" >/dev/null \
    || die 'Embedded metric conversion failed its jq preflight; no API requests or InfluxDB writes were made.'
log 'Metric conversion preflight passed.'
curl_options=(--silent --show-error --connect-timeout 15 --max-time 120)
veeam_tls=()
if [[ $veeamVerifyTLS == false ]]; then
    veeam_tls+=(--insecure)
elif [[ -n $veeamCACert ]]; then
    veeam_tls+=(--cacert "$veeamCACert")
fi
api_base="$veeamBackupProtocol://$veeamBackupServer:$veeamBackupPort"

authenticate() {
    local status basic
    local auth_options=()
    if [[ $veeamAuthMode == app ]]; then
        # RFC 6749 section 2.3.1: encode each component before Basic encoding.
        # This matters for Veeam client IDs, whose URN contains colons.
        basic=$(jq -rn --arg id "$veeamClientId" --arg secret "$veeamClientSecret" \
            '[$id, $secret] | map(@uri | gsub("%20"; "+")) | join(":") | @base64')
        auth_options=(--header "Authorization: Basic $basic" --data-urlencode 'grant_type=client_credentials')
    else
        auth_options=(--data-urlencode 'grant_type=password' \
            --data-urlencode "username=$veeamUsername" --data-urlencode "password=$veeamPassword")
    fi
    # Never include response bodies in errors: authentication errors can contain secrets.
    log "POST /api/oauth2/token ($veeamAuthMode authentication)."
    status=$(curl "${curl_options[@]}" "${veeam_tls[@]}" \
        --output "$temp_dir/auth.json" --write-out '%{http_code}' \
        --request POST "$api_base/api/oauth2/token" \
        --header 'Accept: application/json' --header "x-api-version: $veeamAPIVersion" \
        --header 'Content-Type: application/x-www-form-urlencoded' \
        "${auth_options[@]}") || die "Veeam authentication transport failed."
    log "POST /api/oauth2/token: HTTP $status."
    [[ $status == 200 ]] || die "Veeam $veeamAuthMode authentication returned HTTP $status (check credentials, role and API version)."
    veeamBearer=$(jq -er '.access_token | select(type == "string" and length > 0)' "$temp_dir/auth.json") || die "Authentication did not return an access token."
    log "Authenticated with Veeam API $veeamAPIVersion ($veeamAuthMode)."
}
authenticate

request_get() {
    local path=$1 output=$2
    log "GET $path"
    if ! api_status=$(curl "${curl_options[@]}" "${veeam_tls[@]}" \
        --output "$output" --write-out '%{http_code}' \
        --header "Authorization: Bearer $veeamBearer" \
        --header 'Accept: application/json' --header "x-api-version: $veeamAPIVersion" \
        "$api_base$path"); then
        log "GET $path: transport failed"
        return 1
    fi
    log "GET $path: HTTP $api_status"
}

# Check every permission independently, without collecting/writing metrics.
if [[ $check_api == true ]]; then
    failed=0
    for path in serverInfo sessions backupInfrastructure/managedServers \
        backupInfrastructure/repositories backupInfrastructure/repositories/states \
        backupInfrastructure/proxies backupObjects security/users security/roles restorePoints; do
        query='?skip=0&limit=1'
        [[ $path != serverInfo ]] || query=''
        if [[ $path == sessions || $path == restorePoints ]]; then query+='&orderColumn=CreationTime&orderAsc=false'; fi
        if ! request_get "/api/v1/$path$query" "$temp_dir/check.json"; then
            printf '%s transport failed\n' "/api/v1/$path"
            failed=1
        elif [[ $api_status != 200 ]]; then
            printf '%s HTTP %s\n' "/api/v1/$path" "$api_status"
            failed=1
        elif [[ $path == serverInfo ]]; then
            if jq -e '.buildVersion | type == "string"' "$temp_dir/check.json" >/dev/null 2>&1; then
                printf '%s HTTP 200\n' "/api/v1/$path"
            else
                printf '%s HTTP 200 invalid response\n' "/api/v1/$path"; failed=1
            fi
        elif jq -e '(.data | type == "array") and (.pagination.total | type == "number")' "$temp_dir/check.json" >/dev/null 2>&1; then
            printf '%s HTTP 200 total=%s\n' "/api/v1/$path" "$(jq -r '.pagination.total' "$temp_dir/check.json")"
        else
            printf '%s HTTP 200 invalid response\n' "/api/v1/$path"; failed=1
        fi
    done
    exit "$failed"
fi

api_get() {
    local path=$1 output=$2
    request_get "$path" "$output" || die "Veeam transport failed for ${path%%\?*}."
    if [[ $api_status == 401 ]]; then
        log 'Access token rejected; authenticating again once.'
        authenticate # App grants have no refresh token.
        request_get "$path" "$output" || die "Veeam transport failed for ${path%%\?*}."
    fi
    if [[ $api_status == 403 && $veeamAuthMode == app ]]; then
        case ${path%%\?*} in
            /api/v1/serverInfo)
                log 'App cannot read serverInfo (HTTP 403); server metadata will show Unavailable.'
                jq -n --arg server "$veeamBackupServer" '{vbrId: null, name: $server,
                    buildVersion: "Unavailable", databaseVendor: "Unavailable", platform: "Unavailable"}' > "$output"
                return 0 ;;
            /api/v1/security/users|/api/v1/security/roles)
                log "App cannot read ${path%%\?*} (HTTP 403); skipping this security inventory."
                printf '{"data":[],"pagination":{"total":0,"count":0}}\n' > "$output"
                return 0 ;;
        esac
    fi
    [[ $api_status == 200 ]] || die "Veeam ${path%%\?*} returned HTTP $api_status; no metrics have been written."
    jq -e 'type == "object"' "$output" >/dev/null || die "Invalid JSON response from ${path%%\?*}."
}

# Pagination uses the actual returned count, including servers which cap page size.
collection() {
    local path=$1 name=$2 cap=${3:-0} ordering=${4:-}
    local skip=0 limit count total remaining retained duplicates missing
    : > "$temp_dir/$name.ndjson"
    while :; do
        limit=$veeamPageSize
        if ((cap > 0)); then
            remaining=$((cap - skip))
            ((remaining > 0)) || break
            ((limit <= remaining)) || limit=$remaining
        fi
        api_get "$path?skip=$skip&limit=$limit$ordering" "$temp_dir/page.json"
        jq -e '
            (.data | type == "array") and
            (.pagination.total | type == "number" and . >= 0 and floor == .) and
            (.pagination.count == (.data | length)) and
            (.pagination.total >= (.data | length))
        ' "$temp_dir/page.json" >/dev/null || die "Invalid collection/pagination in $path."
        count=$(jq '.data | length' "$temp_dir/page.json")
        total=$(jq '.pagination.total' "$temp_dir/page.json")
        log "$path: received $count records (skip=$skip, API total=$total)."
        if ((count == 0)); then
            ((skip >= total)) || die "Pagination made no progress for $path."
            break
        fi
        # A server returning more than requested must still obey our overall cap.
        if ((cap > 0 && count > remaining)); then count=$remaining; fi
        jq -c --argjson count "$count" '.data[:$count][]' "$temp_dir/page.json" >> "$temp_dir/$name.ndjson"
        skip=$((skip + count))
        ((skip < total)) || break
    done
    jq -s '.' "$temp_dir/$name.ndjson" > "$temp_dir/$name.json"
    jq -e 'all(.[]; type == "object")' "$temp_dir/$name.json" >/dev/null || die "Invalid non-object record in $path."
    # Offset pagination is not a snapshot: pages may overlap. Keep the newest
    # session USN, or last observed record when USNs are absent/equal. Rows without
    # usable identity remain separate, as the original collector allowed them.
    jq --arg kind "$name" '
        def valid_id: type == "string" and length > 0;
        reduce .[] as $row ({rows: [], seen: {}, duplicates: 0, missing: 0};
            (if ($row.id | valid_id) then
                if $kind == "backupObjects" then
                    if ($row.backupId | valid_id) then [$row.id, $row.backupId] | tojson else null end
                else $row.id end
             else null end) as $key
            | if $key == null then
                .missing += 1 | .rows += [$row]
              elif (.seen | has($key)) then
                .duplicates += 1 | .seen[$key] as $index
                | if $kind == "sessions" and ($row.usn | type) == "number"
                     and (.rows[$index].usn | type) == "number"
                     and $row.usn < .rows[$index].usn then .
                  else .rows[$index] = $row end
              else .seen[$key] = (.rows | length) | .rows += [$row] end)
    ' "$temp_dir/$name.json" > "$temp_dir/normalized.json"
    retained=$(jq '.rows | length' "$temp_dir/normalized.json")
    duplicates=$(jq '.duplicates' "$temp_dir/normalized.json")
    missing=$(jq '.missing' "$temp_dir/normalized.json")
    jq '.rows' "$temp_dir/normalized.json" > "$temp_dir/$name.json"
    if ((duplicates > 0)); then log "WARNING: $path: merged $duplicates duplicate records; collection continues."; fi
    if ((missing > 0)); then log "WARNING: $path: retained $missing records with missing/invalid IDs or incomplete identity; collection continues."; fi
    log "Collected $retained $name from $skip returned records (API total $total)."
}

api_get '/api/v1/serverInfo' "$temp_dir/serverInfo.json"
if [[ $api_status == 200 ]]; then
    jq -e 'all(.vbrId, .name, .buildVersion; type == "string" and length > 0)' "$temp_dir/serverInfo.json" >/dev/null || die 'Invalid serverInfo response.'
    log '/api/v1/serverInfo: received server information.'
fi
collection '/api/v1/sessions' sessions "$veeamJobSessions" '&orderColumn=CreationTime&orderAsc=false'
collection '/api/v1/backupInfrastructure/managedServers' managedServers
collection '/api/v1/backupInfrastructure/repositories' repositories
collection '/api/v1/backupInfrastructure/repositories/states' repositoryStates
collection '/api/v1/backupInfrastructure/proxies' proxies
collection '/api/v1/backupObjects' backupObjects
collection '/api/v1/security/users' users
collection '/api/v1/security/roles' roles
collection '/api/v1/restorePoints' restorePoints "$veeamRestorePoints" '&orderColumn=CreationTime&orderAsc=false'

# Join capacities once by repository ID instead of making one request per repository.
jq --slurpfile states "$temp_dir/repositoryStates.json" '
    ($states[0] | map(select(.id | type == "string" and length > 0)) | INDEX(.id)) as $index
    | map(. + {_state: (if (.id | type) == "string" then $index[.id] else null end)})
' "$temp_dir/repositories.json" > "$temp_dir/joined.json"
mv -- "$temp_dir/joined.json" "$temp_dir/repositories.json"

now=$(date +%s)
normalize_dates() {
    local name=$1 item created ended created_epoch ended_epoch
    log "Preparing $name timestamps ($(jq length "$temp_dir/$name.json") records)."
    : > "$temp_dir/dates.ndjson"
    jq -c '.[]' "$temp_dir/$name.json" > "$temp_dir/records.ndjson"
    while IFS= read -r item; do
        created=$(jq -r '.creationTime // empty' <<< "$item")
        [[ -n $created ]] || die "Missing creationTime in $name."
        created_epoch=$(date -d "$created" +%s) || die "Invalid creationTime in $name."
        ended_epoch=null
        if [[ $name == sessions ]]; then
            ended=$(jq -r '.endTime // empty' <<< "$item")
            if [[ -n $ended ]]; then
                ended_epoch=$(date -d "$ended" +%s) || die "Invalid endTime in sessions."
                ((ended_epoch >= created_epoch)) || die 'Session ends before its creation time.'
            fi
        fi
        jq -c --argjson created "$created_epoch" --argjson ended "$ended_epoch" \
            '. + {_creationTime: $created, _endTime: $ended}' <<< "$item" >> "$temp_dir/dates.ndjson"
    done < "$temp_dir/records.ndjson"
    jq -s '.' "$temp_dir/dates.ndjson" > "$temp_dir/$name.json"
}
normalize_dates sessions
normalize_dates restorePoints

: > "$temp_dir/metrics.lp"
metric_kinds=(serverInfo sessions managedServers repositories proxies backupObjects users roles restorePoints)
metric_names=(veeam_vbr_info veeam_vbr_sessions veeam_vbr_managedservers veeam_vbr_repositories veeam_vbr_proxies veeam_vbr_backupobjects veeam_vbr_users veeam_vbr_roles veeam_vbr_restore_points)
for index in "${!metric_kinds[@]}"; do
    kind=${metric_kinds[$index]}
    measurement=${metric_names[$index]}
    log "Preparing $measurement."
    jq -r --arg kind "$kind" --arg server "$veeamBackupServer" --argjson now "$now" \
        --argjson sessionIdentityTags "$veeamSessionIdentityTags" \
        -f "$temp_dir/metrics.jq" "$temp_dir/$kind.json" > "$temp_dir/$kind.lp"
    log "Prepared $measurement: $(wc -l < "$temp_dir/$kind.lp") points."
    cat -- "$temp_dir/$kind.lp" >> "$temp_dir/metrics.lp"
done
[[ -s $temp_dir/metrics.lp ]] || die 'No metrics were produced.'
if [[ $veeamDryRun == true ]]; then
    cat -- "$temp_dir/metrics.lp"
    log 'Dry run complete; nothing was written to InfluxDB.'
    exit 0
fi

influx_base=${veeamInfluxDBURL%/}
if [[ -n $veeamInfluxDBPort ]]; then influx_base+=":$veeamInfluxDBPort"; fi
org=$(jq -rn --arg value "$veeamInfluxDBOrg" '$value | @uri')
bucket=$(jq -rn --arg value "$veeamInfluxDBBucket" '$value | @uri')
for index in "${!metric_kinds[@]}"; do
    kind=${metric_kinds[$index]}
    measurement=${metric_names[$index]}
    if [[ ! -s $temp_dir/$kind.lp ]]; then
        log "Skipping $measurement: no points to write."
        continue
    fi
    log "Writing $measurement to InfluxDB: $(wc -l < "$temp_dir/$kind.lp") points."
    split -l "$veeamInfluxBatchSize" "$temp_dir/$kind.lp" "$temp_dir/batch-$kind."
    batch_number=0
    for batch in "$temp_dir"/batch-"$kind".*; do
        batch_number=$((batch_number + 1))
        log "Writing $measurement batch $batch_number ($(wc -l < "$batch") points)."
        status=$(curl "${curl_options[@]}" --output "$temp_dir/influx-response.json" \
            --write-out '%{http_code}' --request POST \
            --header "Authorization: Token $veeamInfluxDBToken" \
            --header 'Content-Type: text/plain; charset=utf-8' \
            --data-binary "@$batch" "$influx_base/api/v2/write?org=$org&bucket=$bucket&precision=s") \
            || die "InfluxDB transport failed for $measurement batch $batch_number; earlier batches may have been written."
        log "$measurement batch $batch_number: HTTP $status."
        [[ $status == 204 ]] || die "InfluxDB write returned HTTP $status for $measurement batch $batch_number; check token, bucket and organization. Earlier batches may have been written."
    done
    log "Finished writing $measurement."
done
log 'Collection and InfluxDB writes completed successfully.'
