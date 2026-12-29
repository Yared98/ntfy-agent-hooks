#!/bin/sh
# ntfy-agent-hooks: notify via ntfy on agent events (POSIX sh)

debug_log() {
    if [ "${NTFY_AGENT_DEBUG:-}" = "1" ]; then
        printf 'ntfy-hook: %s\n' "$1" >&2
    fi
}

# Pick first working JSON tool: jq, python3, python
JSON_TOOL=""
detect_json_tool() {
    if command -v jq >/dev/null 2>&1; then
        if printf '{}' | jq -e . >/dev/null 2>&1; then
            JSON_TOOL="jq"
            return 0
        fi
    fi
    for py in python3 python; do
        if command -v "$py" >/dev/null 2>&1; then
            if "$py" -c 'import json' </dev/null >/dev/null 2>&1; then
                JSON_TOOL="$py"
                return 0
            fi
        fi
    done
    return 1
}

to_lower() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

to_upper() {
    printf '%s' "$1" | tr '[:lower:]' '[:upper:]'
}

base_folder_name() {
    p="$1"
    # Trim leading/trailing whitespace
    p=$(printf '%s' "$p" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    # Trim trailing slashes and backslashes
    while :; do
        case "$p" in
            */) p=${p%/} ;;
            *\\) p=${p%\\} ;;
            *) break ;;
        esac
    done
    if [ -z "$p" ]; then
        printf ''
        return
    fi
    # Replace backslashes with forward slashes, then take basename
    p=$(printf '%s' "$p" | tr '\\' '/')
    printf '%s' "${p##*/}"
}

sha256_hex() {
    if command -v sha256sum >/dev/null 2>&1; then
        printf '%s' "$1" | sha256sum | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        printf '%s' "$1" | shasum -a 256 | awk '{print $1}'
    elif command -v openssl >/dev/null 2>&1; then
        printf '%s' "$1" | openssl dgst -sha256 | awk '{print $NF}'
    elif [ "$JSON_TOOL" != "jq" ] && [ -n "$JSON_TOOL" ]; then
        "$JSON_TOOL" -c 'import hashlib,sys; print(hashlib.sha256(sys.argv[1].encode("utf-8")).hexdigest())' "$1" 2>/dev/null
    fi
}

encode_rfc2047_if_needed() {
    val="$1"
    # Check if pure 7-bit ASCII
    non_ascii=$(printf '%s' "$val" | LC_ALL=C tr -d '\000-\177')
    if [ -z "$non_ascii" ]; then
        printf '%s' "$val"
        return
    fi
    if [ "$JSON_TOOL" != "jq" ] && [ -n "$JSON_TOOL" ]; then
        b64=$("$JSON_TOOL" -c 'import base64,sys; print(base64.b64encode(sys.argv[1].encode("utf-8")).decode("ascii"))' "$val" 2>/dev/null)
        printf '=?UTF-8?B?%s?=' "$b64"
    elif command -v base64 >/dev/null 2>&1; then
        b64=$(printf '%s' "$val" | base64 | tr -d '\r\n')
        printf '=?UTF-8?B?%s?=' "$b64"
    else
        printf '%s' "$val"
    fi
}

# Prints the conversation title: $1 if given, else the last custom-title record in
# the last 1 MB of the transcript $2 (Claude Code). One line, at most 80 characters.
get_title() {
    t_raw="$1"
    t_file="$2"
    t_line=""
    if [ -z "$t_raw" ] && [ -n "$t_file" ] && [ -f "$t_file" ]; then
        t_line=$(tail -c 1048576 "$t_file" 2>/dev/null | grep -E '^\{"type": ?"custom-title"' 2>/dev/null | tail -n 1)
    fi
    if [ -z "$t_raw" ] && [ -z "$t_line" ]; then
        return 0
    fi
    if [ "$JSON_TOOL" = "jq" ]; then
        jq -rn --arg raw "$t_raw" --arg line "$t_line" '
            (if $raw != "" then $raw else (($line | fromjson? // {}) | (.customTitle // "") | tostring) end)
            | gsub("[[:space:][:cntrl:]]+"; " ") | sub("^ +"; "") | sub(" +$"; "")
            | .[0:80] | sub(" +$"; "")
        ' 2>/dev/null
    else
        "$JSON_TOOL" -c '
import json, re, sys
raw, line = sys.argv[1], sys.argv[2]
t = raw
if not t and line:
    try:
        t = json.loads(line).get("customTitle") or ""
    except Exception:
        t = ""
t = re.sub(r"[\s\x00-\x1f\x7f]+", " ", str(t)).strip()[:80].rstrip()
sys.stdout.buffer.write(t.encode("utf-8"))
' "$t_raw" "$t_line" 2>/dev/null
    fi
}

get_idle_seconds() {
    if [ -n "${NTFY_AGENT_IDLE_SECONDS:-}" ]; then
        printf '%s' "$NTFY_AGENT_IDLE_SECONDS"
        return
    fi
    os_name=$(uname -s 2>/dev/null || printf '')
    case "$os_name" in
        Darwin)
            if command -v ioreg >/dev/null 2>&1; then
                ioreg -c IOHIDSystem 2>/dev/null | awk '/HIDIdleTime/ {print $NF/1000000000; exit}'
            fi
            ;;
        Linux)
            if command -v xprintidle >/dev/null 2>&1; then
                ms=$(xprintidle 2>/dev/null || printf '')
                if [ -n "$ms" ]; then
                    awk -v m="$ms" 'BEGIN { if (m ~ /^[0-9]+(\.[0-9]+)?$/) print m/1000 }'
                fi
            fi
            ;;
    esac
}

run_main() {
    AGENT=""
    KIND_ARG=""
    TEXT_ARG=""

    while [ $# -gt 0 ]; do
        case "$1" in
            --kind)
                shift
                KIND_ARG="${1:-}"
                ;;
            --kind=*)
                KIND_ARG="${1#--kind=}"
                ;;
            --text)
                shift
                TEXT_ARG="${1:-}"
                ;;
            --text=*)
                TEXT_ARG="${1#--text=}"
                ;;
            -*)
                ;;
            *)
                if [ -z "$AGENT" ]; then
                    AGENT="$1"
                fi
                ;;
        esac
        shift
    done

    # Opt-out for scripted runs (e.g. `claude -p` launched by other tools).
    if [ "${NTFY_AGENT_SKIP:-}" = "1" ]; then
        return 0
    fi
    if [ -z "$AGENT" ]; then
        return 0
    fi

    AGENT_KEY=$(to_lower "$AGENT")
    case "$AGENT_KEY" in
        claude) DISPLAY_NAME="Claude Code" ;;
        cursor) DISPLAY_NAME="Cursor" ;;
        grok)   DISPLAY_NAME="Grok Build" ;;
        agy)    DISPLAY_NAME="Antigravity" ;;
        gemini) DISPLAY_NAME="Gemini CLI" ;;
        codex)  DISPLAY_NAME="Codex" ;;
        *)      return 0 ;;
    esac

    if ! detect_json_tool; then
        debug_log "No working jq, python3, or python found"
        return 0
    fi

    IS_MANUAL=0
    RESOLVED_KIND=""
    FOLDER_NAME=""
    SESSION_ID=""
    P_TITLE=""
    P_TRANSCRIPT=""

    if [ -n "$KIND_ARG" ]; then
        IS_MANUAL=1
        K_LOW=$(to_lower "$KIND_ARG")
        case "$K_LOW" in
            done|attention|error) RESOLVED_KIND="$K_LOW" ;;
            *) return 0 ;;
        esac
    else
        RAW_INPUT=$(cat)
        if [ -z "$RAW_INPUT" ]; then
            return 0
        fi

        P_EVENT_SNAKE=""
        P_EVENT_CAMEL=""
        P_NOTIF_TYPE=""
        P_STATUS=""
        P_TERM_REASON=""
        P_FOLDER_RAW=""
        P_SESSION=""

        if [ "$JSON_TOOL" = "jq" ]; then
            PARSED=$(printf '%s' "$RAW_INPUT" | jq -r '
                def first_non_empty(arr):
                    [arr[] | select(. != null and (. | tostring | length > 0)) | tostring][0] // "";
                "P_EVENT_SNAKE=" + ((.hook_event_name // "") | tostring | @sh),
                "P_EVENT_CAMEL=" + ((.hookEventName // "") | tostring | @sh),
                "P_NOTIF_TYPE=" + ((.notification_type // "") | tostring | @sh),
                "P_STATUS=" + ((.status // "") | tostring | @sh),
                "P_TERM_REASON=" + ((.terminationReason // "") | tostring | @sh),
                "P_FOLDER_RAW=" + (first_non_empty([.cwd, (.workspace_roots[0]? // null), (.workspacePaths[0]? // null), (.workspaceRoots[0]? // null)]) | @sh),
                "P_SESSION=" + (first_non_empty([.session_id, .sessionId, .conversation_id, .conversationId, .rootConversationId]) | @sh),
                "P_TITLE=" + (first_non_empty([.conversation_title, .conversationTitle, .session_title, .sessionTitle]) | @sh),
                "P_TRANSCRIPT=" + (first_non_empty([.transcript_path, .transcriptPath]) | @sh)
            ' 2>/dev/null) || { debug_log "Invalid payload JSON"; return 0; }
            eval "$PARSED"
        else
            PARSED=$(printf '%s' "$RAW_INPUT" | "$JSON_TOOL" -c '
import json, shlex, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(1)
if not isinstance(d, dict):
    sys.exit(1)
def s(v):
    return "" if v is None else str(v)
def first_non_empty(vals):
    for v in vals:
        if v is not None:
            sv = str(v)
            if sv.strip():
                return sv
    return ""
def arr0(key):
    v = d.get(key)
    if isinstance(v, list) and len(v) > 0:
        return v[0]
    return None
out = {
    "P_EVENT_SNAKE": s(d.get("hook_event_name")),
    "P_EVENT_CAMEL": s(d.get("hookEventName")),
    "P_NOTIF_TYPE": s(d.get("notification_type")),
    "P_STATUS": s(d.get("status")),
    "P_TERM_REASON": s(d.get("terminationReason")),
    "P_FOLDER_RAW": first_non_empty([d.get("cwd"), arr0("workspace_roots"), arr0("workspacePaths"), arr0("workspaceRoots")]),
    "P_SESSION": first_non_empty([d.get("session_id"), d.get("sessionId"), d.get("conversation_id"), d.get("conversationId"), d.get("rootConversationId")]),
    "P_TITLE": first_non_empty([d.get("conversation_title"), d.get("conversationTitle"), d.get("session_title"), d.get("sessionTitle")]),
    "P_TRANSCRIPT": first_non_empty([d.get("transcript_path"), d.get("transcriptPath")]),
}
for k, v in out.items():
    print(f"{k}={shlex.quote(v)}")
' 2>/dev/null) || { debug_log "Invalid payload JSON"; return 0; }
            eval "$PARSED"
        fi

        FOLDER_NAME=$(base_folder_name "$P_FOLDER_RAW")
        SESSION_ID="$P_SESSION"

        case "$AGENT_KEY" in
            claude)
                EV=$(to_lower "$P_EVENT_SNAKE")
                if [ "$EV" = "stop" ]; then
                    RESOLVED_KIND="done"
                elif [ "$EV" = "notification" ]; then
                    NT=$(to_lower "$P_NOTIF_TYPE")
                    case "$NT" in
                        permission_prompt|agent_needs_input|elicitation_dialog)
                            RESOLVED_KIND="attention"
                            ;;
                    esac
                fi
                ;;
            cursor)
                EV=$(to_lower "$P_EVENT_SNAKE")
                if [ "$EV" = "stop" ]; then
                    ST=$(to_lower "$P_STATUS")
                    case "$ST" in
                        completed) RESOLVED_KIND="done" ;;
                        error)     RESOLVED_KIND="error" ;;
                    esac
                fi
                ;;
            grok)
                EV_RAW="$P_EVENT_SNAKE"
                if [ -z "$EV_RAW" ]; then
                    EV_RAW="$P_EVENT_CAMEL"
                fi
                EV=$(to_lower "$EV_RAW")
                case "$EV" in
                    stop)         RESOLVED_KIND="done" ;;
                    stopfailure)  RESOLVED_KIND="error" ;;
                    notification) RESOLVED_KIND="attention" ;;
                esac
                ;;
            agy)
                EV=$(to_lower "$P_EVENT_CAMEL")
                if [ "$EV" = "stop" ]; then
                    TR=$(to_upper "$P_TERM_REASON")
                    case "$TR" in
                        ERROR|MAX_INVOCATIONS|MAX_FORCED_INVOCATIONS|MAX_TOKEN_BUDGET_EXCEEDED)
                            RESOLVED_KIND="error"
                            ;;
                        *)
                            RESOLVED_KIND="done"
                            ;;
                    esac
                fi
                ;;
            gemini)
                EV=$(to_lower "$P_EVENT_SNAKE")
                case "$EV" in
                    afteragent)   RESOLVED_KIND="done" ;;
                    notification) RESOLVED_KIND="attention" ;;
                esac
                ;;
            codex)
                EV=$(to_lower "$P_EVENT_SNAKE")
                case "$EV" in
                    stop)              RESOLVED_KIND="done" ;;
                    permissionrequest) RESOLVED_KIND="attention" ;;
                esac
                ;;
        esac

        if [ -z "$RESOLVED_KIND" ]; then
            return 0
        fi
    fi

    # Load configuration
    if [ -n "${NTFY_AGENT_CONFIG:-}" ]; then
        CONFIG_PATH="$NTFY_AGENT_CONFIG"
    else
        CONFIG_PATH="${HOME}/.ntfy-agent-hooks.json"
    fi

    CFG_SERVER="https://ntfy.sh"
    CFG_TOPIC=""
    CFG_TOKEN=""
    CFG_IDLE="120"
    CFG_PRIO_DONE="3"
    CFG_PRIO_ATTN="4"
    CFG_PRIO_ERR="4"
    CFG_AGENT_ALLOWED="1"
    CFG_INCLUDE_TITLE="0"

    if [ -f "$CONFIG_PATH" ]; then
        if [ "$JSON_TOOL" = "jq" ]; then
            CFG_PARSED=$(jq -r --arg agent "$AGENT_KEY" '
                "CFG_SERVER=" + ((.server // "https://ntfy.sh") | tostring | @sh),
                "CFG_TOPIC=" + ((.topic // "") | tostring | @sh),
                "CFG_TOKEN=" + ((.token // "") | tostring | @sh),
                "CFG_IDLE=" + (if .idle_seconds != null then (.idle_seconds | tostring) else "120" end | @sh),
                "CFG_PRIO_DONE=" + (if .priority.done != null then (.priority.done | tostring) else "3" end | @sh),
                "CFG_PRIO_ATTN=" + (if .priority.attention != null then (.priority.attention | tostring) else "4" end | @sh),
                "CFG_PRIO_ERR=" + (if .priority.error != null then (.priority.error | tostring) else "4" end | @sh),
                "CFG_AGENT_ALLOWED=" + (if .agents != null then (if ([.agents[] | ascii_downcase] | index($agent)) != null then "1" else "0" end) else "1" end | @sh),
                "CFG_INCLUDE_TITLE=" + (if (.include_title == true or .include_title == "true" or .include_title == 1 or .include_title == "1") then "1" else "0" end | @sh)
            ' "$CONFIG_PATH" 2>/dev/null) || debug_log "Failed to parse config"
            if [ -n "${CFG_PARSED:-}" ]; then
                eval "$CFG_PARSED"
            fi
        else
            CFG_PARSED=$("$JSON_TOOL" -c '
import json, shlex, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        c = json.load(f)
except Exception:
    sys.exit(1)
if not isinstance(c, dict):
    sys.exit(1)
agent = sys.argv[2]
prio = c.get("priority") if isinstance(c.get("priority"), dict) else {}
agents = c.get("agents")
allowed = "1"
if isinstance(agents, list):
    allowed = "1" if agent in [str(a).strip().lower() for a in agents] else "0"
out = {
    "CFG_SERVER": str(c.get("server") or "https://ntfy.sh"),
    "CFG_TOPIC": str(c.get("topic") or ""),
    "CFG_TOKEN": str(c.get("token") or ""),
    "CFG_IDLE": str(c.get("idle_seconds")) if c.get("idle_seconds") is not None else "120",
    "CFG_PRIO_DONE": str(prio.get("done")) if prio.get("done") is not None else "3",
    "CFG_PRIO_ATTN": str(prio.get("attention")) if prio.get("attention") is not None else "4",
    "CFG_PRIO_ERR": str(prio.get("error")) if prio.get("error") is not None else "4",
    "CFG_AGENT_ALLOWED": allowed,
    "CFG_INCLUDE_TITLE": "1" if str(c.get("include_title")).strip().lower() in ("true", "1") else "0",
}
for k, v in out.items():
    print(f"{k}={shlex.quote(v)}")
' "$CONFIG_PATH" "$AGENT_KEY" 2>/dev/null) || debug_log "Failed to parse config"
            if [ -n "${CFG_PARSED:-}" ]; then
                eval "$CFG_PARSED"
            fi
        fi
    fi

    if [ -n "${NTFY_AGENT_SERVER:-}" ]; then CFG_SERVER="$NTFY_AGENT_SERVER"; fi
    if [ -n "${NTFY_AGENT_TOPIC:-}" ]; then CFG_TOPIC="$NTFY_AGENT_TOPIC"; fi
    if [ -n "${NTFY_AGENT_TOKEN:-}" ]; then CFG_TOKEN="$NTFY_AGENT_TOKEN"; fi
    if [ -n "${NTFY_AGENT_IDLE:-}" ]; then CFG_IDLE="$NTFY_AGENT_IDLE"; fi
    case "$(to_lower "${NTFY_AGENT_INCLUDE_TITLE:-}")" in
        1|true) CFG_INCLUDE_TITLE="1" ;;
        0|false) CFG_INCLUDE_TITLE="0" ;;
    esac

    CFG_SERVER=$(printf '%s' "$CFG_SERVER" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//;s:/*$::')
    CFG_TOPIC=$(printf '%s' "$CFG_TOPIC" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')

    if [ -z "$CFG_SERVER" ] || [ -z "$CFG_TOPIC" ]; then
        return 0
    fi
    if [ "$CFG_AGENT_ALLOWED" != "1" ]; then
        return 0
    fi

    # Resolve token file: reference
    if [ -n "$CFG_TOKEN" ]; then
        CFG_TOKEN=$(printf '%s' "$CFG_TOKEN" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        case "$CFG_TOKEN" in
            file:*)
                TOKEN_PATH="${CFG_TOKEN#file:}"
                TOKEN_PATH=$(printf '%s' "$TOKEN_PATH" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
                case "$TOKEN_PATH" in
                    \~/*) TOKEN_PATH="${HOME}/${TOKEN_PATH#\~/}" ;;
                esac
                if [ -f "$TOKEN_PATH" ]; then
                    CFG_TOKEN=$(tr -d '\r\n' < "$TOKEN_PATH" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
                else
                    debug_log "Token file not found"
                    CFG_TOKEN=""
                fi
                ;;
        esac
    fi

    # Idle gate
    if [ "${CFG_IDLE:-120}" -gt 0 ] 2>/dev/null; then
        MEASURED_IDLE=$(get_idle_seconds)
        if [ -n "$MEASURED_IDLE" ]; then
            SKIP_IDLE=$(awk -v m="$MEASURED_IDLE" -v t="$CFG_IDLE" 'BEGIN { print (m < t) ? 1 : 0 }')
            if [ "$SKIP_IDLE" = "1" ]; then
                return 0
            fi
        fi
    fi

    # De-duplication
    NOW_EPOCH=$(date +%s)
    TMP_BASE="${TMPDIR:-${TMP:-${TEMP:-/tmp}}}"
    TMP_BASE="${TMP_BASE%/}"
    STATE_FILE="${TMP_BASE}/ntfy-agent-hooks.state"
    DEDUP_HASH=""
    KEPT_LINES=""

    if [ -n "$SESSION_ID" ]; then
        DEDUP_HASH=$(sha256_hex "${AGENT_KEY}|${SESSION_ID}|${RESOLVED_KIND}")
        if [ -f "$STATE_FILE" ] && [ -n "$DEDUP_HASH" ]; then
            NEW_STATE=""
            while IFS= read -r line || [ -n "$line" ]; do
                ts=$(printf '%s' "$line" | awk '{print $1}')
                h=$(printf '%s' "$line" | awk '{print $2}')
                case "$ts" in
                    ''|*[!0-9]*) continue ;;
                esac
                age=$((NOW_EPOCH - ts))
                if [ "$age" -le 3600 ]; then
                    if [ "$h" = "$DEDUP_HASH" ] && [ "$age" -lt 15 ]; then
                        return 0
                    fi
                    if [ -z "$NEW_STATE" ]; then
                        NEW_STATE="${ts} ${h}"
                    else
                        NEW_STATE="${NEW_STATE}
${ts} ${h}"
                    fi
                fi
            done < "$STATE_FILE"
            KEPT_LINES="$NEW_STATE"
        fi
    fi

    # Build notification
    case "$RESOLVED_KIND" in
        done)
            KIND_LABEL="Done"
            PRIORITY_VAL="$CFG_PRIO_DONE"
            TAGS_VAL="white_check_mark"
            ;;
        attention)
            KIND_LABEL="Needs you"
            PRIORITY_VAL="$CFG_PRIO_ATTN"
            TAGS_VAL="raising_hand"
            ;;
        error)
            KIND_LABEL="Error"
            PRIORITY_VAL="$CFG_PRIO_ERR"
            TAGS_VAL="x"
            ;;
    esac

    TITLE_PLAIN="${DISPLAY_NAME}: ${KIND_LABEL}"
    TITLE_HDR=$(encode_rfc2047_if_needed "$TITLE_PLAIN")

    if [ "$IS_MANUAL" = "1" ] && [ -n "$TEXT_ARG" ]; then
        BODY=$(printf '%.200s' "$TEXT_ARG")
    elif [ -n "$FOLDER_NAME" ]; then
        BODY="$FOLDER_NAME"
    else
        BODY="(no project)"
    fi

    # Opt-in: append the conversation title (from the payload, else the transcript).
    if [ "$CFG_INCLUDE_TITLE" = "1" ] && [ "$IS_MANUAL" != "1" ]; then
        CONV_TITLE=$(get_title "$P_TITLE" "$P_TRANSCRIPT")
        if [ -n "$CONV_TITLE" ]; then
            if [ -n "$FOLDER_NAME" ]; then
                BODY="${FOLDER_NAME} · ${CONV_TITLE}"
            else
                BODY="$CONV_TITLE"
            fi
        fi
    fi

    URL="${CFG_SERVER}/${CFG_TOPIC}"
    AUTH_BOOL="false"
    if [ -n "$CFG_TOKEN" ]; then
        AUTH_BOOL="true"
    fi

    if [ -n "${NTFY_AGENT_DRYRUN:-}" ]; then
        if [ "$JSON_TOOL" = "jq" ]; then
            DRY_LINE=$(jq -nc \
                --arg url "$URL" \
                --arg title "$TITLE_HDR" \
                --argjson priority "$PRIORITY_VAL" \
                --arg tags "$TAGS_VAL" \
                --arg body "$BODY" \
                --argjson auth "$AUTH_BOOL" \
                '{url:$url,title:$title,priority:$priority,tags:$tags,body:$body,auth:$auth}' 2>/dev/null)
        else
            DRY_LINE=$("$JSON_TOOL" -c 'import json,sys; print(json.dumps({"url":sys.argv[1],"title":sys.argv[2],"priority":int(sys.argv[3]),"tags":sys.argv[4],"body":sys.argv[5],"auth":sys.argv[6]=="true"}, separators=(",",":")))' \
                "$URL" "$TITLE_HDR" "$PRIORITY_VAL" "$TAGS_VAL" "$BODY" "$AUTH_BOOL" 2>/dev/null)
        fi
        printf '%s\n' "$DRY_LINE" >> "$NTFY_AGENT_DRYRUN"
    else
        # The token goes through curl's stdin config (-K -), never on the command line,
        # so it does not show up in the process list.
        AUTH_CFG=""
        if [ -n "$CFG_TOKEN" ]; then
            AUTH_CFG="header = \"Authorization: Bearer ${CFG_TOKEN}\""
        fi
        printf '%s\n' "$AUTH_CFG" | curl -sS -o /dev/null --max-time 3 -K - \
            -X POST \
            -H "Title: ${TITLE_HDR}" \
            -H "Priority: ${PRIORITY_VAL}" \
            -H "Tags: ${TAGS_VAL}" \
            --data-binary "$BODY" \
            "$URL" >/dev/null 2>&1 || debug_log "curl request failed"
    fi

    if [ -n "$SESSION_ID" ] && [ -n "$DEDUP_HASH" ]; then
        if [ -z "$KEPT_LINES" ]; then
            printf '%s %s\n' "$NOW_EPOCH" "$DEDUP_HASH" > "$STATE_FILE"
        else
            printf '%s\n%s %s\n' "$KEPT_LINES" "$NOW_EPOCH" "$DEDUP_HASH" > "$STATE_FILE"
        fi
    fi
}

run_main "$@" || true
exit 0
