#!/usr/bin/env bash
# Test suite: builds throwaway Codex and Claude Code homes with a fake `codex`
# binary and checks lethe against them. Never touches your real sessions.
set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
LETHE=$ROOT/lethe
# Canonical path: macOS has a trailing slash in $TMPDIR and /tmp is a symlink.
WORK=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/lethe-test.XXXXXX")" && pwd -P)
trap 'rm -rf -- "$WORK"' EXIT

export CODEX_HOME=$WORK/codex CLAUDE_CONFIG_DIR=$WORK/claude
export XDG_DATA_HOME=$WORK/data XDG_CACHE_HOME=$WORK/cache NO_COLOR=1
export PATH=$WORK/bin:$PATH
DB=$CODEX_HOME/state_5.sqlite
PROJ=$WORK/proj
CPROJ=$CLAUDE_CONFIG_DIR/projects/-work-proj
export TRASH=$XDG_DATA_HOME/lethe/trash # used inside check expressions
passed=0 failed=0

# Portable `touch -d @EPOCH FILE` (BSD touch has no -d @).
# A Claude Code transcript gets the same date in its messages: it is their activity.
set_mtime() {
    perl -MPOSIX=strftime -e '
        my ($t, $f) = @ARGV;
        if ($f =~ m{/projects/[^/]+/[^/]+\.jsonl$}) {
            my $stamp = strftime("%Y-%m-%dT%H:%M:%S.000Z", gmtime $t);
            open my $in, "<", $f or die; my @lines = <$in>; close $in;
            s/"timestamp":"[^"]*"/"timestamp":"$stamp"/g for @lines;
            open my $out, ">", $f or die; print $out @lines; close $out;
        }
        utime $t, $t, $f or die' "$1" "$2"
}

# ── Codex fixture ────────────────────────────────────────────────────────────

mkdir -p "$CODEX_HOME/sessions/2026/01/01" "$CODEX_HOME/archived_sessions" "$WORK/bin" "$PROJ/sub" "$WORK/other"
sqlite3 "$DB" "
    CREATE TABLE threads (
        id TEXT PRIMARY KEY, rollout_path TEXT NOT NULL, created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL, source TEXT NOT NULL, model_provider TEXT NOT NULL,
        cwd TEXT NOT NULL, title TEXT NOT NULL, archived INTEGER NOT NULL DEFAULT 0,
        preview TEXT NOT NULL DEFAULT '', recency_at INTEGER NOT NULL DEFAULT 0,
        agent_nickname TEXT);
    ALTER TABLE threads ADD COLUMN has_user_event INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE threads ADD COLUMN tokens_used INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE threads ADD COLUMN first_user_message TEXT NOT NULL DEFAULT '';
    CREATE TABLE thread_spawn_edges (
        parent_thread_id TEXT NOT NULL, child_thread_id TEXT NOT NULL PRIMARY KEY, status TEXT NOT NULL);"

codex_file() {
    if (($2)); then
        printf '%s' "$CODEX_HOME/archived_sessions/rollout-2026-01-01T00-00-00-$1.jsonl"
    else
        printf '%s' "$CODEX_HOME/sessions/2026/01/01/rollout-2026-01-01T00-00-00-$1.jsonl"
    fi
}

# codex_session ID AGE_DAYS ARCHIVED SOURCE PROVIDER CWD TITLE TEXT [nofile]
codex_session() {
    local id=$1 days=$2 archived=$3 source=$4 provider=$5 cwd=$6 title=$7 text=$8 file
    local ts=$(($(date +%s) - days * 86400))
    file=$(codex_file "$id" "$archived")
    if [[ ${9:-} != nofile ]]; then
        {
            printf '{"type":"session_meta","payload":{"id":"%s","cwd":"%s"}}\n' "$id" "$cwd"
            printf '{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<environment_context>secretword</environment_context>"}]}}\n'
            [[ -z $text ]] ||
                printf '{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"%s"}]}}\n' "$text"
        } >"$file"
        set_mtime "$ts" "$file"
    fi
    sqlite3 "$DB" "INSERT INTO threads (id, rollout_path, created_at, updated_at, source, model_provider, cwd, title, archived, preview, recency_at, agent_nickname) VALUES ('$id', '$file', $ts, $ts, '$source', '$provider',
        '$cwd', '$title', $archived, '$text', $ts, NULL);"
}

A=aaaaaaaa-0000-4000-8000-000000000001 # codex: old cli session in PROJ
B=bbbbbbbb-0000-4000-8000-000000000002 # codex: exec session in PROJ/sub
C=cccccccc-0000-4000-8000-000000000003 # codex: subagent spawned by A
D=dddddddd-0000-4000-8000-000000000004 # codex: archived, other provider
E=eeeeeeee-0000-4000-8000-000000000005 # codex: empty, active right now
F=ffffffff-0000-4000-8000-000000000006 # codex: index entry without transcript
codex_session "$A" 100 0 cli openai "$PROJ" "Refactor parser" "please refactor the Parser"
codex_session "$B" 2 0 exec openai "$PROJ/sub" "Run tests" "run the test suite"
codex_session "$C" 100 0 '{"subagent":{"thread_spawn":{}}}' openai "$PROJ" "" "child work"
codex_session "$D" 40 1 vscode headroom "$WORK/other" "Old idea" "an old idea"
codex_session "$E" 0 0 cli openai "$WORK/other" "" ""
codex_session "$F" 50 0 cli openai "$WORK/other" "Ghost" "" nofile
sqlite3 "$DB" "INSERT INTO thread_spawn_edges VALUES ('$A', '$C', 'closed');
               UPDATE threads SET agent_nickname = 'Kepler', preview = '' WHERE id = '$C';"
# Padding (not a message) so that --sort size has a known order.
printf '%05000d\n' 0 >>"$(codex_file "$A" 0)"
printf '%03000d\n' 0 >>"$(codex_file "$B" 0)"
set_mtime "$(($(date +%s) - 100 * 86400))" "$(codex_file "$A" 0)"
set_mtime "$(($(date +%s) - 2 * 86400))" "$(codex_file "$B" 0)"

# Fake codex: applies delete/archive/unarchive to the fixture.
cat >"$WORK/bin/codex" <<EOF
#!/usr/bin/env bash
set -e
echo "\$*" >>"$WORK/codex.log"
id=\${@: -1}
path=\$(sqlite3 "$DB" "SELECT rollout_path FROM threads WHERE id = '\$id';")
[[ -n \$path ]] || { echo "no session \$id" >&2; exit 1; }
case \$1 in
    delete)
        # Test hook: write to another transcript while a deletion runs.
        if [[ -f "$WORK/on-delete" ]]; then echo '{}' >>"\$(cat "$WORK/on-delete")"; rm -f "$WORK/on-delete"; fi
        # Test hook: remove another transcript while a deletion runs.
        if [[ -f "$WORK/on-delete-rm" ]]; then rm -f -- "\$(cat "$WORK/on-delete-rm")"; rm -f "$WORK/on-delete-rm"; fi
        rm -f -- "\$path"
        sqlite3 "$DB" "DELETE FROM threads WHERE id = '\$id'; DELETE FROM thread_spawn_edges WHERE child_thread_id = '\$id';" ;;
    archive) sqlite3 "$DB" "UPDATE threads SET archived = 1 WHERE id = '\$id';" ;;
    unarchive) sqlite3 "$DB" "UPDATE threads SET archived = 0 WHERE id = '\$id';" ;;
esac
EOF
chmod +x "$WORK/bin/codex"
cp "$WORK/bin/codex" "$WORK/codex.fake"
# Fake claude: records how it was started.
printf '#!/bin/sh\necho "$*" >>"%s/claude.log"\n' "$WORK" >"$WORK/bin/claude"
chmod +x "$WORK/bin/claude"

# ── Claude Code fixture ──────────────────────────────────────────────────────

G=11111111-0000-4000-8000-000000000007 # claude: old session in PROJ, with a bundle
H=22222222-0000-4000-8000-000000000008 # claude: empty session
I=33333333-0000-4000-8000-000000000009 # claude: open in a running Claude Code
mkdir -p "$CPROJ" "$CLAUDE_CONFIG_DIR/sessions"

# claude_session ID AGE_DAYS CWD TITLE PROMPT
claude_session() {
    local id=$1 ts=$(($(date +%s) - $2 * 86400)) file=$CPROJ/$1.jsonl
    {
        printf '{"type":"user","isMeta":true,"cwd":"%s","entrypoint":"cli","timestamp":"2026-01-01T10:00:00.000Z","sessionId":"%s","message":{"role":"user","content":"<command-name>/clear</command-name>"}}\n' "$3" "$id"
        if [[ -n $5 ]]; then
            printf '{"type":"user","cwd":"%s","timestamp":"2026-01-01T10:00:01.000Z","message":{"role":"user","content":"%s"}}\n' "$3" "$5"
            printf '{"type":"assistant","cwd":"%s","timestamp":"2026-01-01T10:00:02.000Z","message":{"model":"claude-test-1","role":"assistant","content":[{"type":"thinking","thinking":"hidden"},{"type":"text","text":"Sure, done."}]}}\n' "$3"
        fi
        [[ -z $4 ]] || printf '{"type":"ai-title","aiTitle":"%s","sessionId":"%s"}\n' "$4" "$id"
    } >"$file"
    set_mtime "$ts" "$file"
}
claude_session "$G" 60 "$PROJ" "Design the cache" "how should we cache the parser output"
claude_session "$H" 30 "$WORK/other" "" ""
claude_session "$I" 20 "$WORK/other" "Live work" "keep going"
mkdir -p "$CPROJ/$G/subagents" "$CLAUDE_CONFIG_DIR/session-env/$G" "$CLAUDE_CONFIG_DIR/file-history/$G"
echo '{}' >"$CPROJ/$G/subagents/agent-x.jsonl"
set_mtime "$(($(date +%s) - 60 * 86400))" "$CPROJ/$G/subagents/agent-x.jsonl"
set_mtime "$(($(date +%s) - 60 * 86400))" "$CPROJ/$G.jsonl"
# I is registered as a running session of this very shell (with its start time on Linux).
start=""
if [[ -r /proc/$$/stat ]]; then
    read -ra stat <<<"$(sed 's/^.*) //' "/proc/$$/stat")"
    start=${stat[19]}
fi
printf '{"pid":%d,"sessionId":"%s","procStart":"%s"}\n' "$$" "$I" "$start" >"$CLAUDE_CONFIG_DIR/sessions/$$.json"
# A stale manifest: dead pid, must not protect anything.
printf '{"pid":999999999,"sessionId":"%s"}\n' "$H" >"$CLAUDE_CONFIG_DIR/sessions/999999999.json"

cp -a "$CODEX_HOME" "$WORK/codex.pristine"
cp -a "$CLAUDE_CONFIG_DIR" "$WORK/claude.pristine"
reset_fixture() {
    rm -rf "$CODEX_HOME" "$CLAUDE_CONFIG_DIR" "$XDG_DATA_HOME"
    cp -a "$WORK/codex.pristine" "$CODEX_HOME"
    cp -a "$WORK/claude.pristine" "$CLAUDE_CONFIG_DIR"
    : >"$WORK/codex.log"
    : >"$WORK/claude.log"
    rm -f "$WORK/on-delete"
    cp "$WORK/codex.fake" "$WORK/bin/codex"
}

# claude_chat ID AGE_DAYS CWD ROLE:TEXT... — a Claude Code transcript of linked messages.
claude_chat() {
    local id=$1 days=$2 cwd=$3 file=$CPROJ/$1.jsonl parent=null n=0 arg
    shift 3
    : >"$file"
    for arg; do
        n=$((n + 1))
        jq -cn --arg role "${arg%%:*}" --arg text "${arg#*:}" --arg uuid "$id-$n" --argjson parent "$parent" \
            --arg cwd "$cwd" '{type: $role, uuid: $uuid, parentUuid: $parent, cwd: $cwd,
              timestamp: "2026-01-01T10:00:00.000Z",
              message: (if $role == "user" then {role: "user", content: $text}
                        else {role: "assistant", model: "claude-test-1", content: [{type: "text", text: $text}]} end)}' \
            >>"$file"
        parent="\"$id-$n\""
    done
    set_mtime "$(($(date +%s) - days * 86400))" "$file"
}

# ── Assertions ───────────────────────────────────────────────────────────────

ok() { passed=$((passed + 1)) && printf '  ✓ %s\n' "$1"; }
ko() { failed=$((failed + 1)) && printf '  ✗ %s\n%s\n' "$1" "${2:-}" | sed '2,$s/^/      /'; }
check() { if eval "$2"; then ok "$1"; else ko "$1" "${3:-}"; fi; }

# expect_ids NAME "EXPECTED IDS" ARGS... — `list --ids ARGS` must print exactly EXPECTED.
expect_ids() {
    local name=$1 expected actual
    expected=$(tr ' ' '\n' <<<"$2" | sed '/^$/d' | sort | tr '\n' ' ')
    shift 2
    actual=$("$LETHE" list --ids "$@" | sort | tr '\n' ' ')
    if [[ $actual == "$expected" ]]; then ok "$name"; else ko "$name" "expected: $expected"$'\n'"got:      $actual"; fi
}

# expect_status NAME CODE ARGS...
expect_status() {
    local name=$1 code=$2 status=0
    shift 2
    "$LETHE" "$@" >/dev/null 2>&1 </dev/null || status=$?
    if ((status == code)); then ok "$name"; else ko "$name" "expected exit $code, got $status"; fi
}

codex_exists() { [[ -n $(sqlite3 "$DB" "SELECT id FROM threads WHERE id = '$1';") ]]; }
archived() { [[ $(sqlite3 "$DB" "SELECT archived FROM threads WHERE id = '$1';") == 1 ]]; }

# ── Tests ────────────────────────────────────────────────────────────────────

echo "portability"
# macOS bash reads `$VAR●` as one name under some locales: brace them.
out=$(perl -ne 'print "$.: $_" if /\$[A-Za-z_]\w*[^\x00-\x7f]/' "$LETHE")
check "no unbraced variable before non-ASCII text" '[[ -z $out ]]' "$out"
# The top CHANGELOG section is the next or current version, never an older one.
version=$("$LETHE" --version | cut -d' ' -f2)
top=$(grep -m1 '^## ' "$ROOT/CHANGELOG.md" | cut -d' ' -f2)
# Characters, not bytes: macOS awk counts the bytes of ◉ and ◔.
out=$("$LETHE" --help | perl -CSD -ne 'print if length > 81')
check "--help fits 80 columns" '[[ -z $out ]]' "$out"
check "CHANGELOG starts with Unreleased or the current version" '[[ $top == Unreleased || $top == "$version" ]]' \
    "top: $top, version: $version"

echo "filters"
expect_ids "no filter lists both agents" "$A $B $C $D $E $F $G $H $I"
expect_ids "--claude" "$G $H $I" --claude
expect_ids "--agent codex" "$A $B $C $D $E $F" --agent codex
expect_ids "--archived" "$D" --archived
expect_ids "--running: open in an agent" "$I" --running
expect_ids "--recent: closed, active in the last 10 minutes" "$E" --recent
expect_ids "--idle: neither running nor archived" "$A $B $C $F $G $H" --idle
expect_ids "--unarchived (and its old name --active)" "$A $B $C $E $F $G $H $I" --active
expect_ids "--older-than" "$A $C $F $G" --older-than 45d
expect_ids "--newer-than" "$B $E" --newer-than 1w
expect_ids "--dir includes subdirectories, both agents" "$A $B $C $G" --dir "$PROJ"
out=$(cd "$WORK" && "$LETHE" list --ids --dir proj/sub)
check "--dir with a relative path" '[[ $out == "$B" ]]' "$out"
out=$(cd "$WORK/other" && "$LETHE" list --ids --dir ../proj/gone/../sub/./)
check "--dir with .. and . is resolved even through a directory that is gone" '[[ $out == "$B" ]]' "$out"
expect_ids "--dir does not match sibling prefixes" "" --dir "${PROJ%/proj}/pro"
expect_ids "--mode subagent" "$C" --mode subagent
expect_ids "--provider" "$G $H $I" --provider anthropic
expect_ids "--empty" "$E $H" --empty
expect_ids "--missing" "$F" --missing
expect_ids "--grep searches both agents, case-insensitive" "$A $G" --grep PARSER
expect_ids "--grep ignores injected context" "" --grep secretword
expect_ids "--grep ignores hidden reasoning" "" --grep hidden
expect_ids "filters combine with AND" "$A $C" --codex --dir "$PROJ" --older-than 30d
expect_ids "--keep spares the latest sessions of each project, both agents together; subagents follow their root" "$A $C $D $F $H $I" --keep 1
# A subagent written to after its session still takes the session's rank.
reset_fixture
ts=$(($(date +%s) - 86400))
set_mtime "$ts" "$(codex_file "$C" 0)"
sqlite3 "$DB" "UPDATE threads SET updated_at = $ts, recency_at = $ts WHERE id = '$C';"
out=$("$LETHE" list --ids --keep 2 --dir "$PROJ")
check "--keep: a subagent newer than its session does not take its place" '[[ -z $out ]]' "$out"
reset_fixture
mv "$WORK/other" "$WORK/other.moved"
expect_ids "--orphans" "$D $E $F $H $I" --orphans
mv "$WORK/other.moved" "$WORK/other"
expect_ids "id prefix" "$G" 11111111
expect_ids "--opt=value syntax" "$B" --mode=exec
expect_status "invalid --sort" 2 list --sort name
check "--sort oldest" '[[ $("$LETHE" list --ids --sort oldest --codex | head -n 1) == "$A" || $("$LETHE" list --ids --sort oldest --codex | head -n 1) == "$C" ]]' "$("$LETHE" list --ids --sort oldest --codex)"

echo "output"
order=$("$LETHE" list --ids --sort size --codex | tr '\n' ' ')
check "--sort size: biggest first, missing last" '[[ $order == "$A $B "* && $order == *" $F " ]]' "$order"
check "list --json" '"$LETHE" list --json | jq -e "length == 9 and (map(select(.open)) | map(.id)) == [\"$I\"]" >/dev/null'
out=$("$LETHE" list --json)
check "list --json: agent, status and path" \
    'jq -e --arg d "$D" --arg g "$G" --arg gp "$CPROJ/$G.jsonl" "(map(select(.id == \$d))[0] | .agent == \"codex\" and .status == \"archived\") and (map(select(.id == \$g))[0] | .agent == \"claude\" and .status == \"active\" and .path == \$gp)" <<<"$out" >/dev/null' "$out"
out=$("$LETHE" list --claude)
check "Claude titles come from ai-title" '[[ $out == *"Design the cache"* ]]' "$out"
out=$("$LETHE" list --codex)
check "subagents are folded under their session" '[[ $out == *"▸ Refactor parser · 1 subagent"* && $out != *Kepler* ]]' "$out"
out=$("$LETHE" list --codex --subagents)
check "... unfolded with --subagents, named after their nickname, without the tag" \
    '[[ $out == *"▾ Refactor parser"* && $out == *"└─ Kepler"* && $out != *"subagent · Kepler"* ]]' "$out"
out=$("$LETHE" stats)
check "stats" '[[ $out == *Total*9* && $out == *"1 running session(s), protected"*"list --running"* && $out == *"1 session(s) closed in the last 10 minutes, protected"*"list --recent"* ]]' "$out"
out=$("$LETHE" show "$E" 2>&1; "$LETHE" show "$A" 2>&1)
check "show: the status reads running or idle" \
    '[[ $out == *"recent (closed, active in the last 10 minutes: protected)"* && $out == *"  idle  "* ]]' "$out"
out=$("$LETHE" show "$A")
check "show (codex)" '[[ $out == *"please refactor the Parser"* && $out != *secretword* ]]' "$out"
out=$("$LETHE" show "$G")
check "show (claude) counts subagent transcripts" '[[ $out == *"1 subagent: subagent ("* ]]' "$out"
check "show (claude) skips reasoning and wrappers" \
    '[[ $out == *"how should we cache"* && $out == *"Sure, done."* && $out != *hidden* && $out != *command-name* ]]' "$out"
perl -pi -e 's/Design the cache/Cache design v2/' "$CPROJ/$G.jsonl" && set_mtime "$(($(date +%s) - 86400))" "$CPROJ/$G.jsonl"
out=$("$LETHE" list --claude)
check "the Claude index picks up modified transcripts" '[[ $out == *"Cache design v2"* ]]' "$out"

echo "safety"
expect_status "unknown option" 2 list --bogus
expect_status "invalid duration" 2 list --older-than 3x
expect_status "two statuses at once" 2 list --running --idle
expect_status "delete without filter is refused" 2 delete -y
expect_status "an agent alone is not a filter" 2 delete --claude -y
expect_status "an empty --dir is refused, not the current directory" 2 delete --dir '' -n
expect_status "... --dir= too" 2 list --dir=
expect_status "--yes is not a list option" 2 list --yes
out=$( { "$LETHE" stats "$A"; "$LETHE" trash empty 30d; "$LETHE" pick -- "$A"; "$LETHE" list --yes; } 2>&1 </dev/null) || true
check "an id given to a command that takes none is called an argument, not an option" \
    '[[ $(grep -c "unexpected argument .*: this command takes no session id" <<<"$out") == 3 && $out == *"option '"'"'--yes'"'"' is not valid"* && $out != *"option '"'"'$A"* && $out != *"option '"'"'30d"* ]]' "$out"
expect_status "unknown id" 1 delete -y 99999999
expect_status "non-interactive delete needs --yes" 1 delete "$A"
reset_fixture
"$LETHE" delete --older-than 30d --dry-run >/dev/null
check "--dry-run changes nothing" '[[ ! -s $WORK/codex.log && -f $CPROJ/$G.jsonl ]] && codex_exists "$A"'

reset_fixture
out=$("$LETHE" delete -y "$I" 2>&1)
check "an open Claude session is never deleted" '[[ -f $CPROJ/$I.jsonl && $out == *"open in a running agent"* ]]' "$out"
out=$("$LETHE" delete -y "$E" 2>&1)
check "a session active in the last 10 minutes is skipped" '[[ $out == *"active in the last 10 minutes"* ]] && codex_exists "$E"' "$out"
"$LETHE" delete -y --force "$E" >/dev/null 2>&1
check "--force includes recent sessions" '! codex_exists "$E"'
out=$("$LETHE" delete -y --force "$I" 2>&1)
check "--force never includes open sessions" '[[ -f $CPROJ/$I.jsonl ]]' "$out"

# The 10-minute window at its edges: one constant serves both agents.
reset_fixture
for age in 540 660; do
    ts=$(($(date +%s) - age))
    set_mtime "$ts" "$(codex_file "$B" 0)"
    sqlite3 "$DB" "UPDATE threads SET updated_at = $ts, recency_at = $ts WHERE id = '$B';"
    out=$("$LETHE" delete -n "$B" 2>&1) || true
    if ((age == 540)); then
        check "a session closed 9 minutes ago is still protected" '[[ $out == *"active in the last 10 minutes"* ]]' "$out"
    else
        check "... one closed 11 minutes ago is not" '[[ $out == *"Delete 1 session"* && $out != *"active in the last 10 minutes"* ]]' "$out"
    fi
done

reset_fixture
exec 9<"$(codex_file "$A" 0)" # A is now open, like a running Codex holds its rollout
out=$("$LETHE" delete -y "$C" 2>&1)
check "a subagent of an open Codex session is protected" '[[ $out == *"spawned by a session that is open"* ]] && codex_exists "$C"' "$out"
out=$("$LETHE" delete -y --force "$C" 2>&1)
check "... even with --force" '[[ $out == *"spawned by a session that is open"* ]] && codex_exists "$C"' "$out"
out=$("$LETHE" delete -y "$A" 2>&1)
check "an open Codex session and its subagents are protected" 'codex_exists "$A" && codex_exists "$C" && [[ ! -s $WORK/codex.log ]]' "$out"
exec 9<&-

reset_fixture
exec 9<"$CPROJ/$G.jsonl" # a process holds the Claude transcript open
out=$("$LETHE" delete -y "$G" 2>&1) || true
exec 9<&-
check "a Claude session whose transcript a process holds open is protected" '[[ $out == *"open in a running agent"* && -f $CPROJ/$G.jsonl ]]' "$out"
reset_fixture
exec 9<"$CPROJ/$G/subagents/agent-x.jsonl" # ... or only one of its subagents
out=$("$LETHE" delete -y "$G" 2>&1) || true
exec 9<&-
check "... and so is one whose subagent transcript is held open" '[[ $out == *"open in a running agent"* && -f $CPROJ/$G.jsonl ]]' "$out"

reset_fixture
set_mtime "$(date +%s)" "$(codex_file "$C" 0)" # C just finished: recent, so protected
out=$("$LETHE" delete -y "$A" 2>&1) || true
check "a session whose subagent is protected is left alone" \
    '[[ $out == *"part of a subagent tree with a protected session"* ]] && codex_exists "$A" && codex_exists "$C" && [[ ! -s $WORK/codex.log ]]' "$out"

echo "actions"
reset_fixture
"$LETHE" delete -y "$A" >"$WORK/out" 2>&1
check "codex delete also removes spawned subagents" '! codex_exists "$A" && ! codex_exists "$C" && codex_exists "$B"' "$(cat "$WORK/out")"
check "children are deleted before parents" '[[ $(head -n 1 "$WORK/codex.log") == "delete --force $C" ]]' "$(cat "$WORK/codex.log")"

reset_fixture
"$LETHE" delete -y "$G" >"$WORK/out" 2>&1
check "claude delete moves the whole session to the trash" \
    '[[ ! -e $CPROJ/$G.jsonl && ! -e $CPROJ/$G && ! -e $CLAUDE_CONFIG_DIR/session-env/$G && ! -e $CLAUDE_CONFIG_DIR/file-history/$G ]]' \
    "$(cat "$WORK/out")"
out=$("$LETHE" trash)
check "trash list" '[[ $out == *"Design the cache"* && $out == *"1 session(s) in the trash"* ]]' "$out"
"$LETHE" trash restore 1111 >/dev/null
check "trash restore puts every file back" \
    '[[ -f $CPROJ/$G.jsonl && -f $CPROJ/$G/subagents/agent-x.jsonl && -d $CLAUDE_CONFIG_DIR/session-env/$G ]] && [[ -z $(ls -A "$TRASH") ]]'
"$LETHE" delete -y "$G" >/dev/null 2>&1
mkdir -p "$CLAUDE_CONFIG_DIR/session-env/$G"
expect_status "restore never overwrites" 1 trash restore "$G"
"$LETHE" trash empty -y >/dev/null
check "trash empty" '[[ -z $(ls -A "$TRASH") ]]'

echo "picker"
reset_fixture
"$LETHE" delete -y "$G" >/dev/null 2>&1
export LETHE_STATE=$WORK/picker LETHE_FILTERS=""
mkdir -p "$LETHE_STATE"
printf '%s\n' all >"$LETHE_STATE/agent"
printf '%s\n' all >"$LETHE_STATE/status"
printf '%s\n' recent >"$LETHE_STATE/sort"
printf '%s\n' all >"$LETHE_STATE/filter"
: >"$LETHE_STATE/grep"
: >"$LETHE_STATE/dir"
picker_ids() { "$LETHE" __rows | cut -f 1 | sort | tr '\n' ' '; }
check "picker: column titles come first when the panel layout is on" \
    '[[ $(LETHE_COLUMNS=1 "$LETHE" __rows | head -n 1) == *"AGENT"*"PROJECT"*"TITLE"* ]]'
"$LETHE" __rows >/dev/null
out=$(FZF_SELECT_COUNT=2 "$LETHE" __marked "$A" "$B")
sum=$("$LETHE" list --json "$A" "$B" | jq '[.[].size] | add / 1024 * 10 | floor / 10')
check "picker: the list label sums the marked sessions" '[[ $out == " 2 marked · ${sum}K ·"* ]]' "$out (expected ${sum}K)"
out=$(REINDEX=0 bash -c 'source <(sed "s/^main \"\$@\"\$//" "$1"); choose_lines filter' _ "$LETHE" | perl -pe 's/\e\[[0-9;]*m//g')
check "picker: Ctrl-F lists filters with their counts" \
    '[[ $(grep "^empty" <<<"$out") =~ [[:space:]]2[[:space:]] && $(grep "^missing" <<<"$out") =~ [[:space:]]1[[:space:]] ]]' "$out"
out=$(REINDEX=0 bash -c 'source <(sed "s/^main \"\$@\"\$//" "$1"); choose_lines dir "$2"' _ "$LETHE" "$B" | perl -pe 's/\e\[[0-9;]*m//g')
printf '=%s' "$PROJ" >"$LETHE_STATE/dir"
check "picker: a project chosen with Ctrl-W excludes the projects below it" '[[ $(picker_ids) == "$A " ]]' "$(picker_ids)"
: >"$LETHE_STATE/dir"
check "picker: Ctrl-W lists projects, the current one first" \
    '[[ $(sed -n 3p <<<"$out") == "$PROJ/sub"$'"'"'\t'"'"'* ]]' "$out"
out=""
for _ in 1 2 3 4 5; do "$LETHE" __state status && out+="$(<"$LETHE_STATE/status") "; done
check "picker: Ctrl-S cycles running, recent, idle, archived, all" '[[ $out == "running recent idle archived all " ]]' "$out"
printf 'running\n' >"$LETHE_STATE/status"
check "picker: Ctrl-S running lists the open sessions only" '[[ $(picker_ids) == "$I " ]]' "$(picker_ids)"
printf 'recent\n' >"$LETHE_STATE/status"
check "picker: Ctrl-S recent lists the sessions closed in the last 10 minutes" '[[ $(picker_ids) == "$E " ]]' "$(picker_ids)"
printf 'running\n' >"$LETHE_STATE/status"
check "picker: the prompt and footer show the status" \
    '[[ $("$LETHE" __state prompt) == *running* && $(NO_COLOR=1 "$LETHE" __state footer) == *"Ctrl-S status: running"* ]]'
printf 'claude\n' >"$LETHE_STATE/agent" && printf 'idle\n' >"$LETHE_STATE/status"
"$LETHE" __state status
check "picker: Ctrl-S skips archived for Claude Code" '[[ $(<"$LETHE_STATE/status") == all ]]'
printf 'all\n' >"$LETHE_STATE/agent"
printf 'full\n' >"$LETHE_STATE/keys" && printf 'size\n' >"$LETHE_STATE/sort"
out=$(NO_COLOR=1 "$LETHE" __state footer)
check "picker: the footer shows where each switch stands" \
    '[[ $out == *"Ctrl-T agent: all"* && $out == *"Ctrl-O sort: size"* && $out == *"Ctrl-G find: off"* ]]' "$out"
check "picker: the prompt shows a non-default sort" '[[ $("$LETHE" __state prompt) == *"by size"* ]]'
printf 'recent\n' >"$LETHE_STATE/sort"
printf 'stats\n' >"$LETHE_STATE/panel" && printf 'codex\n' >"$LETHE_STATE/agent"
out=$(NO_COLOR=1 FZF_PREVIEW_COLUMNS=60 "$LETHE" __preview "$A")
check "picker: Ctrl-B shows the stats of the listed sessions in the panel" \
    '[[ $out == *"Disk usage (typed text not applied)"* && $out == *"codex"* && $out != *"claude  "* ]] && perl -CSD -ne "exit 1 if length > 61" <<<"$out"' "$out"
out=$(NO_COLOR=1 FZF_PREVIEW_COLUMNS=47 "$LETHE" __preview "$A")
# fzf's scroll indicator (e.g. 1/36) covers the end of the first line.
check "picker: in a 47-column panel the Ctrl-B title and bars fit" \
    '[[ $(head -n 1 <<<"$out" | perl -pe "s/\e\[[0-9;]*m//g") == "Disk usage (typed text not applied)" && $out == *"codex "* ]] && grep "█" <<<"$out" | perl -CSD -ne "exit 1 if length > 48"' "$out"
printf 'conversation\n' >"$LETHE_STATE/panel" && printf 'all\n' >"$LETHE_STATE/agent"
printf 'full\n' >"$LETHE_STATE/keys"
"$LETHE" __state keys
check "picker: F1 switches to the short key list" '[[ $(<"$LETHE_STATE/keys") == short && $("$LETHE" __state footer) == *"F1 all keys"* ]]'
"$LETHE" __state keys
printf '#!/bin/sh\ncat >"%s/clipboard"\n' "$WORK" >"$WORK/bin/pbcopy" && chmod +x "$WORK/bin/pbcopy"
out=$(WAYLAND_DISPLAY="" DISPLAY="" "$LETHE" __copy "$A" </dev/null 2>&1)
check "picker: Ctrl-Y copies the command that resumes the session" \
    '[[ $(<"$WORK/clipboard") == "cd $PROJ && codex resume $A" && -z $out ]]' "$(cat "$WORK/clipboard" 2>/dev/null)"$'\n'"$out"
# macOS always has /usr/bin/pbcopy: a pbcopy that fails stands for "no clipboard".
printf '#!/bin/sh\nexit 1\n' >"$WORK/bin/pbcopy"
out=$(WAYLAND_DISPLAY="" DISPLAY="" "$LETHE" __copy "$A" </dev/null 2>&1)
rm -f "$WORK/bin/pbcopy"
check "picker: without a clipboard tool, Ctrl-Y says so and shows the command to copy by hand" \
    '[[ $out == *"cd $PROJ && codex resume $A"* && $out == *"copy it from here"* && $out == *"Press Enter to return"* ]]' "$out"
"$LETHE" __state filter
check "picker: Ctrl-F shows empty sessions" '[[ $(picker_ids) == "$H $E " ]]' "$(picker_ids)"
check "picker: prompt names the filter" '[[ $("$LETHE" __state prompt) == "all agents · empty ❯ " ]]'
printf '%s\n' trash >"$LETHE_STATE/filter"
check "picker: the trash view has its column titles once" \
    '[[ $(LETHE_COLUMNS=1 "$LETHE" __rows | grep -c AGENT) == 1 ]]' "$(LETHE_COLUMNS=1 "$LETHE" __rows)"
check "picker: the trash view lists trashed sessions" '[[ $(picker_ids) == trash:claude-$G.* ]]' "$(picker_ids)"
out=$("$LETHE" __preview "$("$LETHE" __rows | cut -f 1)")
check "picker: trashed sessions can be read" '[[ $out == *"in the trash"* && $out == *"how should we cache"* ]]' "$out"
printf '%s\n' all >"$LETHE_STATE/filter"
"$LETHE" __state dir "$B"
check "picker: Ctrl-W keeps the current project" '[[ $(picker_ids) == "$B " ]]' "$(picker_ids)"
"$LETHE" __state dir "$B"
"$LETHE" __state grep parser
check "picker: Ctrl-G searches the conversations" '[[ $(picker_ids) == "$A " ]]' "$(picker_ids)"
out=$(NO_COLOR="" "$LETHE" __preview "$A" | perl -pe 's/\e\[[0-9;]*m//g')
check "picker: with Ctrl-G the preview shows the messages that mention the text" \
    '[[ $out == *"1 of 2 messages mention “parser”"* && $out == *"refactor the Parser"* ]]' "$out"
out=$("$LETHE" __preview "$A")
check "picker: an empty open-session list does not break the preview" '[[ $out == *Parser* ]]' "$out"
: >"$LETHE_STATE/grep" && : >"$LETHE_STATE/dir" && printf '%s\n' trash >"$LETHE_STATE/filter"
entry=$("$LETHE" __rows | cut -f 1)
out=$("$LETHE" __resume "$entry" </dev/null 2>&1)
check "picker: Ctrl-R in the trash restores the session" \
    '[[ $entry == trash:* && -f $CPROJ/$G.jsonl && ! -e $TRASH/${entry#trash:} && $out == *"restored"* ]]' "$entry"$'\n'"$out"
unset LETHE_STATE LETHE_FILTERS

reset_fixture
"$LETHE" delete --missing -y >/dev/null 2>&1
check "delete --missing" '! codex_exists "$F" && codex_exists "$A"'

reset_fixture
"$LETHE" archive --dir "$PROJ/sub" -y >/dev/null 2>&1
check "archive" 'archived "$B" && ! archived "$A"'
"$LETHE" unarchive "$B" "$D" -y >/dev/null 2>&1
check "unarchive" '! archived "$B" && ! archived "$D"'
out=$("$LETHE" archive "$G" -y 2>&1)
check "Claude sessions cannot be archived" '[[ $out == *"cannot be archived"* && -f $CPROJ/$G.jsonl ]]' "$out"

reset_fixture
printf '#!/bin/sh\nexit 0\n' >"$WORK/bin/codex"
status=0
"$LETHE" delete -y "$B" >"$WORK/out" 2>&1 || status=$?
check "a no-op codex is reported as a failure" '((status == 1)) && grep -q "not updated" "$WORK/out"' "$(cat "$WORK/out")"

echo "hardening"
reset_fixture
ln -s "$CODEX_HOME" "$WORK/codex-link"
exec 9<"$(codex_file "$A" 0)" # A is open, as a running Codex holds its rollout
out=$(CODEX_HOME=$WORK/codex-link "$LETHE" delete -y "$A" 2>&1) || true
exec 9<&-
check "open sessions are seen through a symlinked CODEX_HOME" \
    '[[ $out == *"open in a running agent"* ]] && codex_exists "$A"' "$out"

reset_fixture
mv "$CODEX_HOME/sessions" "$WORK/moved-sessions"
mv "$CODEX_HOME/archived_sessions" "$WORK/moved-archived"
ln -s "$WORK/moved-sessions" "$CODEX_HOME/sessions"
ln -s "$WORK/moved-archived" "$CODEX_HOME/archived_sessions"
exec 8<"$(codex_file "$A" 0)" 9<"$(codex_file "$D" 1)" # both held open by a running Codex
out=$("$LETHE" delete -y --force "$A" "$D" 2>&1) || true
exec 8<&- 9<&-
check "open sessions are seen through symlinked sessions and archived_sessions" \
    '[[ $out == *"open in a running agent"* ]] && codex_exists "$A" && codex_exists "$D" && [[ ! -s $WORK/codex.log ]]' "$out"
rm -rf "$WORK/moved-sessions" "$WORK/moved-archived"
reset_fixture

mv "$CLAUDE_CONFIG_DIR/projects" "$WORK/moved-projects"
ln -s "$WORK/moved-projects" "$CLAUDE_CONFIG_DIR/projects"
expect_ids "Claude sessions are seen through a symlinked projects directory" "$G $H $I" --claude
exec 9<"$CPROJ/$G.jsonl" # G is held open by a running agent
out=$("$LETHE" delete -y "$G" "$H" 2>&1) || true
exec 9<&-
check "open Claude sessions are seen through a symlinked projects directory" \
    '[[ $out == *"open in a running agent"* && -f $CPROJ/$G.jsonl && ! -e $CPROJ/$H.jsonl ]]' "$out"
rm -rf "$WORK/moved-projects"
reset_fixture

sqlite3 "$DB" "UPDATE threads SET has_user_event = 1 WHERE id = '$E';"
expect_ids "a Codex session with a user event is not empty" "$H" --empty
sqlite3 "$DB" "UPDATE threads SET first_user_message = 'continue the migration' WHERE id = '$E';"
out=$("$LETHE" list --codex)
check "Codex titles fall back to the first user message" '[[ $out == *"continue the migration"* ]]' "$out"
printf '%s\n' \
    '{"type":"user","cwd":"/w","timestamp":"2026-01-01T10:00:00.000Z","message":{"role":"user","content":"<command-name>/review</command-name>"}}' \
    '{"type":"assistant","cwd":"/w","timestamp":"2026-01-01T10:00:01.000Z","message":{"model":"claude-test-1","role":"assistant","content":[{"type":"text","text":"Reviewed."}]}}' \
    >"$CPROJ/$H.jsonl"
expect_ids "a Claude session started by a command, with a reply, is not empty" "" --empty --claude
printf '%s\n' '{"type":"user","cwd":"/w","timestamp":"2026-01-01T10:00:00.000Z","message":{"role":"user","content":[{"type":"image","source":{}}]}}' \
    >"$CPROJ/$H.jsonl"
expect_ids "an image-only Claude session is not empty" "" --empty --claude

reset_fixture
moved=$(codex_file "$D" 1)
sqlite3 "$DB" "UPDATE threads SET rollout_path = '$CODEX_HOME/sessions/gone/rollout-x-$D.jsonl' WHERE id = '$D';"
expect_ids "a transcript the index lost track of is not missing" "$F" --missing
check "and it can still be read" '"$LETHE" show "$D" | grep -q "an old idea"'
sqlite3 "$DB" "UPDATE threads SET rollout_path = '${moved#"$CODEX_HOME"/}' WHERE id = '$D';"
expect_ids "relative index paths are under CODEX_HOME" "$F" --missing
printf '%s\n' '{"type":"session_meta","payload":{"id":"x"}}' \
    '{"type":"event_msg","payload":{"type":"user_message","message":"event only question"}}' \
    '{"type":"event_msg","payload":{"type":"agent_message","message":"event only answer"}}' >"$moved"
out=$("$LETHE" show "$D")
check "Codex transcripts with only message events can be read" \
    '[[ $out == *"event only question"* && $out == *"event only answer"* ]]' "$out"

reset_fixture
set_mtime "$(date +%s)" "$(codex_file "$B" 0)"
out=$("$LETHE" delete -y "$B" 2>&1)
check "a transcript written after the index counts as recent activity" \
    '[[ $out == *"active in the last 10 minutes"* ]] && codex_exists "$B"' "$out"

reset_fixture
codex_file "$B" 0 >"$WORK/on-delete"
out=$("$LETHE" delete -y "$A" "$B" 2>&1) || true
check "a session written to after the plan is left alone" \
    '[[ $out == *"changed since the plan"* ]] && codex_exists "$B" && ! codex_exists "$A"' "$out"

# pty_answer open|append|reply ARG ARGS... — runs `lethe ARGS` on a terminal and,
# at the [y/N] question, opens the file ARG (held until lethe exits, like a Codex
# resuming the session) or appends a line to it, then answers y; with reply, it
# answers ARG instead. A "Press Enter to return" prompt is answered with Enter.
pty_answer() {
    python3 - "$LETHE" "$@" <<'PTY' 2>&1
import os, pty, select, sys
lethe, action, path = sys.argv[1:4]
pid, fd = pty.fork()
if pid == 0:
    os.execv(lethe, [lethe] + sys.argv[4:])
buf, held, sent, back = b"", None, False, False
answered = 0
while select.select([fd], [], [], 30)[0]:
    try:
        data = os.read(fd, 4096)
    except OSError:
        break
    if not data:
        break
    buf += data
    if action == "replyall" and buf.count(b"[y/N]") > answered:
        answered = buf.count(b"[y/N]")
        os.write(fd, path.encode() + b"\n")
        continue
    if not sent and b"[y/N]" in buf:
        if action == "open":
            held = open(path)
        elif action == "append":
            with open(path, "a") as f:
                f.write("{}\n")
        os.write(fd, (path if action == "reply" else "y").encode() + b"\n")
        sent = True
    if sent and not back and b"Press Enter to return" in buf:
        os.write(fd, b"\n")
        back = True
if os.waitpid(pid, os.WNOHANG)[0] == 0:
    os.kill(pid, 9)
    os.waitpid(pid, 0)
print(buf.decode(errors="replace"))
PTY
}
if command -v python3 >/dev/null 2>&1; then
    reset_fixture
    out=$(pty_answer open "$(codex_file "$B" 0)" delete "$A" "$B")
    check "a session opened during the confirmation is left alone" \
        '[[ $out == *"$B was opened meanwhile"* ]] && codex_exists "$B" && ! codex_exists "$A"' "$out"
    reset_fixture
    out=$(pty_answer open "$(codex_file "$A" 0)" delete "$A")
    check "... and so is its subagent tree" \
        'codex_exists "$A" && codex_exists "$C" && [[ ! -s $WORK/codex.log ]]' "$out"
    reset_fixture
    out=$(pty_answer open "$(codex_file "$C" 0)" delete "$A")
    check "... whichever session of the tree is opened" \
        'codex_exists "$A" && codex_exists "$C" && [[ $out == *"$A skipped: its subagent tree"* ]]' "$out"
    reset_fixture
    out=$(pty_answer open "$(codex_file "$A" 0)" delete "$C")
    check "... and a subagent alone, when its parent is opened" 'codex_exists "$C"' "$out"
    reset_fixture
    out=$(pty_answer append "$(codex_file "$A" 0)" delete "$A")
    check "a subagent tree written to during the confirmation is left alone" \
        'codex_exists "$A" && codex_exists "$C" && [[ ! -s $WORK/codex.log ]]' "$out"
    reset_fixture
    out=$(pty_answer append "$(codex_file "$C" 0)" delete "$A")
    check "... whichever session of the tree is written to" 'codex_exists "$A" && codex_exists "$C"' "$out"

    # Only y or yes confirms; Enter (the default N) and anything else cancel.
    reset_fixture
    out=$(pty_answer reply "" delete "$A")
    check "Enter at the confirmation cancels" '[[ $out == *Cancelled* ]] && codex_exists "$A"' "$out"
    check "deleting Codex sessions says it is for good, plan and question" \
        '[[ $out == *"Codex sessions are deleted for good"* && $out == *"Permanently delete 2 session(s)? [y/N]"* ]]' "$out"
    out=$(LETHE_STATE=$WORK/st pty_answer reply "" __action delete "$A" "$G")
    check "picker: Ctrl-D on Codex and Claude Code sessions says which are deleted for good" \
        '[[ $out == *"go to the trash"* && $out == *"deleted for good"* && $out == *"Delete 3 session(s), 2 of them permanently? [y/N]"* ]] && codex_exists "$A"' "$out"
    reset_fixture
    out=$(pty_answer reply no delete "$A")
    check "... and so does no" '[[ $out == *Cancelled* ]] && codex_exists "$A"' "$out"
    reset_fixture
    out=$(pty_answer reply yes delete "$A")
    check "... while yes deletes" '! codex_exists "$A"' "$out"
    reset_fixture
    out=$(LETHE_STATE=$WORK/st pty_answer reply y __action toggle "$B" "$D")
    check "picker: Ctrl-X archives an active session and unarchives an archived one" \
        'archived "$B" && codex_exists "$B" && codex_exists "$D" && ! archived "$D"' "$out"
    if [[ -d /proc/self/fd ]]; then
        # The picker's own preview still reading a big transcript (fzf's
        # --preview tags it with LETHE_PREVIEW) does not make the session open.
        reset_fixture
        LETHE_PREVIEW=$WORK/st sleep 30 3<"$CPROJ/$G.jsonl" &
        preview=$!
        out=$(LETHE_STATE=$WORK/st pty_answer reply "" __action delete "$G")
        check "picker: Ctrl-D during the preview of a session stops the preview, not the action" \
            '[[ $out == *"Delete 1 session(s)"* && $out != *"open in a running agent"* ]] && ! kill -0 "$preview" 2>/dev/null' "$out"
        kill "$preview" 2>/dev/null || true
        wait "$preview" 2>/dev/null || true
        # Another process holding it, even of another picker, still protects it.
        LETHE_PREVIEW=$WORK/other sleep 30 3<"$CPROJ/$G.jsonl" &
        preview=$!
        out=$(LETHE_STATE=$WORK/st "$LETHE" __action delete "$G" </dev/null 2>&1)
        check "... while another process holding it keeps it protected" \
            '[[ $out == *"open in a running agent"* ]] && kill -0 "$preview" 2>/dev/null' "$out"
        kill "$preview" 2>/dev/null || true
        wait "$preview" 2>/dev/null || true
    fi
    reset_fixture
    "$LETHE" delete -y "$G" >/dev/null 2>&1
    entry=$(echo "$TRASH"/*)
    out=$(LETHE_STATE=$WORK/st pty_answer reply "" __action delete "trash:${entry##*/}")
    check "picker: Ctrl-D in the trash asks before deleting for good" \
        '[[ $out == *"Delete them permanently?"*Cancelled* && -d $entry ]]' "$out"
fi

# Agent processes of ours whose /proc/PID/fd cannot be read (Codex makes itself
# non-dumpable): each only puts its own agent's sessions at risk.
if [[ $(uname -s) == Linux ]] && command -v python3 >/dev/null 2>&1; then
    # start_blind NAME WRITE_TO|"" ARG... — a non-dumpable NAME process, which
    # appends to WRITE_TO once started; sets blind to its pid.
    start_blind() {
        rm -f "$WORK/blind.ready"
        python3 - "$WORK/blind.ready" "$@" <<'BLIND' &
import ctypes, sys, time
libc = ctypes.CDLL(None)
libc.prctl(15, sys.argv[2].encode(), 0, 0, 0)  # PR_SET_NAME
libc.prctl(4, 0, 0, 0, 0)  # PR_SET_DUMPABLE 0: /proc/PID/fd becomes unreadable
time.sleep(1.1)
if sys.argv[3]:
    with open(sys.argv[3], "a") as f: f.write("\n")
open(sys.argv[1], "w").close()
time.sleep(30)
BLIND
        blind=$!
        for _ in $(seq 100); do [[ ! -e $WORK/blind.ready ]] || break; sleep 0.05; done
    }
    stop_blind() {
        kill "$blind" 2>/dev/null || true
        wait "$blind" 2>/dev/null || true
    }

    # By default, a Codex open in a terminal keeps every Codex session from
    # changing (deleting one is permanent), but not the Claude Code ones.
    reset_fixture
    start_blind codex ""
    out=$("$LETHE" delete -y "$B" 2>&1) || true
    out2=$("$LETHE" archive -y "$B" 2>&1) || true
    out3=$("$LETHE" delete -y "$G" 2>&1) || true
    mkdir -p "$WORK/nops"
    printf '#!/bin/sh\nexit 1\n' >"$WORK/nops/ps"
    chmod +x "$WORK/nops/ps"
    out4=$(PATH=$WORK/nops:$PATH "$LETHE" delete -y "$B" 2>&1) || true
    stop_blind
    check "a blind Codex: without ps, it is still named by its pid" \
        '[[ $out4 == *"Codex is open (pid $blind)"*"Nothing to do"* ]] && codex_exists "$B"' "$out4"
    check "a blind Codex: no Codex session changes, and --trust-idle is suggested" \
        '[[ $out == *"Codex is open (pid $blind"*"pass --trust-idle"*"Nothing to do"* && $out2 == *"Nothing to do"* ]] && codex_exists "$B" && ! archived "$B"' "$out"$'\n'"$out2"
    check "a blind Codex does not keep Claude Code sessions from changing" '[[ ! -e $CPROJ/$G.jsonl ]]' "$out3"

    # Codex and Claude Code sessions together: only the Codex ones are left alone,
    # and a dry run shows that plan without asking anything.
    reset_fixture
    start_blind codex ""
    dry=$("$LETHE" delete -n "$B" "$G" 2>&1 </dev/null) || true
    out=$("$LETHE" delete -y "$B" "$G" 2>&1) || true
    stop_blind
    check "a blind Codex, dry run: the plan shows the Codex session skipped, nothing is asked" \
        '[[ $dry == *"Skipped 1 protected"*"hides which session it holds"*"Dry run"* && $dry != *"Go on anyway"* ]]' "$dry"
    check "a blind Codex, mixed selection: the Claude Code session changes, the Codex one is kept" \
        'codex_exists "$B" && [[ ! -e $CPROJ/$G.jsonl ]]' "$out"

    reset_fixture
    start_blind codex "$(codex_file "$A" 0)"
    out=$("$LETHE" delete -y --trust-idle "$A" "$B" "$G" 2>&1) || true
    stop_blind
    check "--trust-idle: the rollout a blind Codex wrote since it started is kept, the rest changes" \
        'codex_exists "$A" && ! codex_exists "$B" && [[ ! -e $CPROJ/$G.jsonl ]]' "$out"

    reset_fixture
    start_blind codex "" resume "$D"
    out=$("$LETHE" delete -y --trust-idle "$D" 2>&1) || true
    stop_blind
    check "--trust-idle: the session on a blind Codex's command line is kept" 'codex_exists "$D"' "$out"

    # Interactively (Ctrl-D in the picker), lethe says which Codex is in the way
    # and asks whether to go on as --trust-idle would.
    reset_fixture
    start_blind codex "$(codex_file "$A" 0)"
    out=$(pty_answer reply n delete "$B")
    kept=0
    # shellcheck disable=SC2034 # read by check
    ! codex_exists "$B" || kept=1
    out2=$(pty_answer replyall y delete "$A" "$B")
    stop_blind
    check "a blind Codex, interactively: it is named and answering no changes nothing" \
        '[[ $out == *"Codex is open (pid $blind"*"Go on anyway? [y/N]"*"Nothing to do"* ]] && ((kept))' "$out"
    check "a blind Codex, interactively: answering yes spares only the sessions it holds" \
        'codex_exists "$A" && ! codex_exists "$B"' "$out2"

    # Resumed without naming the session (nothing is written to it before the
    # next turn): which one it holds is unknown.
    reset_fixture
    start_blind codex "" resume --last
    out=$("$LETHE" delete -y --trust-idle "$B" 2>&1) || true
    stop_blind
    check "--trust-idle: a blind Codex that resumed an unnamed session still keeps Codex sessions" \
        '[[ $out == *"(pid $blind) hides which session it holds: close it to change this one"* && $out != *--trust-idle* ]] && codex_exists "$B"' "$out"

    reset_fixture
    start_blind claude ""
    out=$("$LETHE" delete -y "$G" 2>&1) || true
    out2=$("$LETHE" delete -y "$B" 2>&1) || true
    stop_blind
    check "a blind Claude Code without a registration: no Claude session changes" \
        '[[ $out == *"(pid $blind) whose open files cannot be listed could hold it"* && -e $CPROJ/$G.jsonl ]]' "$out"
    check "a blind Claude Code does not keep Codex sessions from changing" '! codex_exists "$B"' "$out2"

    reset_fixture
    start_blind claude ""
    printf '{"pid":%d,"sessionId":"%s"}\n' "$blind" "$H" >"$CLAUDE_CONFIG_DIR/sessions/$blind.json"
    out=$("$LETHE" delete -y "$G" 2>&1) || true
    stop_blind
    check "a blind Claude Code that registered its session blocks nothing else" '[[ ! -e $CPROJ/$G.jsonl ]]' "$out"
fi

reset_fixture
cat >"$WORK/bin/codex" <<EOF
#!/usr/bin/env bash
# Deleting B takes 6 s (past the 5 s between checks), and meanwhile a Codex opens D.
if [[ \$* == "delete --force $B" ]]; then
    sleep 30 <"$(codex_file "$D" 1)" >/dev/null 2>&1 &
    echo \$! >"$WORK/holder.pid"
    sleep 6
fi
exec "$WORK/codex.fake" "\$@"
EOF
chmod +x "$WORK/bin/codex"
out=$("$LETHE" delete -y "$B" "$D" 2>&1) || true
kill "$(cat "$WORK/holder.pid")" 2>/dev/null || true
check "a session opened during a long deletion is left alone" \
    '[[ $out == *"$D was opened meanwhile"* ]] && codex_exists "$D" && ! codex_exists "$B"' "$out"

reset_fixture
chmod a-w "$CLAUDE_CONFIG_DIR/session-env"
out=$("$LETHE" delete -y "$G" 2>&1) || true
chmod u+w "$CLAUDE_CONFIG_DIR/session-env"
# (as root the read-only directory would not stop the move)
((EUID == 0)) || check "a failed move to the trash puts everything back" \
    '[[ -f $CPROJ/$G.jsonl && -d $CPROJ/$G && -d $CLAUDE_CONFIG_DIR/file-history/$G && -z $(ls -A "$TRASH" 2>/dev/null) ]]' "$out"
"$LETHE" delete -y "$G" >/dev/null 2>&1
manifest=$(echo "$TRASH"/*/manifest.json)
jq --arg bad "$WORK/outside.jsonl" '.items[0] = $bad' "$manifest" >"$manifest.new" && mv "$manifest.new" "$manifest"
expect_status "restore refuses manifest paths outside the Claude directory" 1 trash restore "$G"
check "and moves nothing" '[[ ! -e $WORK/outside.jsonl && ! -e $CPROJ/$G.jsonl ]]'

reset_fixture
printf '%s\n' '{"type":"assistant","cwd":"/w","timestamp":"2026-01-01T10:00:01.000Z","message":{"model":"claude-test-1","role":"assistant","content":[{"type":"text","text":"**Done** with `make test`, and here is a fairly long sentence that has to wrap on word boundaries."}]}}' \
    >>"$CPROJ/$G.jsonl"
out=$(NO_COLOR="" FZF_PREVIEW_COLUMNS=30 "$LETHE" __preview "$G" | perl -pe 's/\e\[[0-9;]*m//g')
check "the preview wraps on words and renders light Markdown" \
    '[[ $out == *"Done with make test"* && $out != *"**"* ]] && ! awk "length > 30 { exit 1 }" <<<"$out"' "$out"
out=$(FZF_PREVIEW_COLUMNS=30 PAGER=cat "$LETHE" __page "$G" </dev/null | perl -pe 's/\e\[[0-9;]*m//g')
check "Enter reads the conversation full width, even with the preview shown" \
    '[[ $out == *"here is a fairly long sentence that has to wrap"* ]]' "$out"

reset_fixture
# Ctrl-C while a session moves to the trash (the signal reaches the whole
# process group): the session ends up fully moved, never half.
mkdir -p "$WORK/slow"
printf '#!/bin/sh\nsleep 0.3\nexec /bin/mv "$@"\n' >"$WORK/slow/mv" && chmod +x "$WORK/slow/mv"
PATH=$WORK/slow:$PATH perl -e 'setpgrp; exec @ARGV' "$LETHE" delete -y "$G" >/dev/null 2>&1 &
group=$!
for _ in $(seq 200); do
    [[ -z $(ls "$TRASH"/*/files/file-history 2>/dev/null) ]] || break # one item moved
    sleep 0.05
done
kill -TERM -- "-$group" 2>/dev/null || true
wait "$group" 2>/dev/null || true
sleep 1.5
items=("$CPROJ/$G.jsonl" "$CPROJ/$G" "$CLAUDE_CONFIG_DIR/session-env/$G" "$CLAUDE_CONFIG_DIR/file-history/$G")
present=0
for item in "${items[@]}"; do [[ ! -e $item ]] || present=$((present + 1)); done
check "Ctrl-C during a trash move leaves the session whole" '((present == 0 || present == 4))' "$present of 4 items left"

# The same for a restore: the session comes back whole, or stays in the trash.
reset_fixture
"$LETHE" delete -y "$G" >/dev/null 2>&1
PATH=$WORK/slow:$PATH perl -e 'setpgrp; exec @ARGV' "$LETHE" trash restore "$G" >/dev/null 2>&1 &
group=$!
for _ in $(seq 200); do
    [[ ! -e $CPROJ/$G.jsonl ]] || break # the transcript is back
    sleep 0.05
done
kill -TERM -- "-$group" 2>/dev/null || true
wait "$group" 2>/dev/null || true
sleep 1.5
present=0
for item in "${items[@]}"; do [[ ! -e $item ]] || present=$((present + 1)); done
check "Ctrl-C during a restore leaves the session whole" '((present == 0 || present == 4))' "$present of 4 items restored"

echo "branches"
reset_fixture
# A rewind (the second prompt was edited), parallel tool results (one with a
# queued note) and a compaction whose logical parent is written after it.
{
    entry() { printf '{"type":"%s","uuid":"%s","parentUuid":%s,"cwd":"%s","timestamp":"2026-01-01T10:00:00.000Z","message":{"role":"%s","model":"claude-test-1","content":%s}}\n' "$1" "$2" "$3" "$PROJ" "$1" "$4"; }
    entry user u1 null '"first question"'
    entry assistant a1 '"u1"' '[{"type":"text","text":"first answer"}]'
    entry user u2 '"a1"' '"abandoned prompt"'
    entry assistant a2 '"u2"' '[{"type":"text","text":"abandoned reply"}]'
    entry user u2b '"a1"' '"kept prompt"'
    entry assistant t1 '"u2b"' '[{"type":"tool_use","id":"x","name":"Read","input":{}}]'
    entry user r1 '"t1"' '[{"type":"tool_result","tool_use_id":"x","content":"ok"}]'
    entry user r2 '"t1"' '[{"type":"tool_result","tool_use_id":"y","content":"ok"},{"type":"text","text":"queued note"}]'
    entry assistant a3 '"r1"' '[{"type":"text","text":"after tools"}]'
    printf '{"type":"system","subtype":"compact_boundary","uuid":"cb","parentUuid":null,"logicalParentUuid":"late"}\n'
    printf '{"type":"attachment","uuid":"late","parentUuid":"a3"}\n'
    entry user u3 '"cb"' '"after compaction"'
    entry assistant a5 '"u3"' '[{"type":"text","text":"final answer"}]'
    printf '{"type":"ai-title","aiTitle":"Branchy","sessionId":"%s"}\n' "$G"
} >"$CPROJ/$G.jsonl"
set_mtime "$(($(date +%s) - 3600))" "$CPROJ/$G.jsonl"
out=$("$LETHE" show "$G")
check "show follows the active branch only" \
    '[[ $out == *"kept prompt"* && $out == *"queued note"* && $out == *"after tools"* && $out == *"final answer"* && $out != *"abandoned prompt"* && $out != *"abandoned reply"* ]]' "$out"
check "and says how many branches are hidden" '[[ $out == *"1 abandoned branch(es) hidden"* ]]' "$out"
out=$("$LETHE" export "$G" --all-branches)
check "export --all-branches labels abandoned messages" \
    '[[ $out == *$'"'"'## You (abandoned)\n\nabandoned prompt'"'"'* && $out == *"## Claude (abandoned)"* && $out == *$'"'"'## You\n\nkept prompt'"'"'* ]]' "$out"
out=$("$LETHE" export "$G")
check "export keeps the active branch by default" '[[ $out != *"abandoned"* && $out == *"final answer"* ]]' "$out"
expect_ids "--grep searches abandoned branches too" "$G" --grep "abandoned reply"
out=$("$LETHE" list --claude)
check "list shows the abandoned-branch badge" '[[ $out == *"⑂1 Branchy"* ]]' "$out"
mkdir -p "$WORK/branches" && printf 'all\n' >"$WORK/branches/branches"
out=$(LETHE_STATE=$WORK/branches "$LETHE" __preview "$G")
check "picker: Alt-B state shows abandoned branches in the preview" \
    '[[ $out == *"You (abandoned)"* && $out == *"abandoned reply"* ]]' "$out"
printf 'all\n' >"$WORK/branches/filter" && : >"$WORK/branches/grep" && : >"$WORK/branches/dir"
printf 'all\n' >"$WORK/branches/agent" && printf 'all\n' >"$WORK/branches/status"
check "picker: the prompt says when all branches are shown" \
    '[[ $(LETHE_STATE=$WORK/branches "$LETHE" __state prompt) == *"⑂ all branches"* ]]'
parent=a5
for n in $(seq 1 30); do
    printf '{"type":"user","uuid":"m%d","parentUuid":"%s","message":{"role":"user","content":"more %d"}}\n' "$n" "$parent" "$n"
    parent=m$n
done >>"$CPROJ/$G.jsonl"
set_mtime "$(($(date +%s) - 3600))" "$CPROJ/$G.jsonl"
out=$(LETHE_STATE=$WORK/branches "$LETHE" __preview "$G")
check "picker: a long preview keeps the abandoned messages" \
    '[[ $out == *"abandoned prompt"* && $out == *"more messages"* && $out == *"more 30"* ]]' "$out"
check "list --json counts abandoned branches" \
    '"$LETHE" list --json --claude | jq -e "map(select(.id == \"$G\"))[0].abandoned_branches == 1" >/dev/null'
# A last line cut short (a write interrupted) is skipped: it does not reset what
# the lines before it said. The entries are kept outside the per-line state
# (the index was quadratic in the number of lines).
printf '{"type":"user","uuid":"cut","parentUuid":"m30","message":{"role":"us' >>"$CPROJ/$G.jsonl"
set_mtime "$(($(date +%s) - 3600))" "$CPROJ/$G.jsonl"
out=$("$LETHE" list --json --claude | jq -c "map(select(.id == \"$G\"))[0] | [.title, .abandoned_branches]")
check "a cut last line keeps the title and branches of an old session" '[[ $out == '"'"'["Branchy",1]'"'"' ]]' "$out"

reset_fixture
out=$("$LETHE" resume "$I" 2>&1) || true
check "resume refuses a session that is already open" '[[ $out == *"already open"* && ! -s $WORK/claude.log ]]' "$out"
expect_status "resume refuses subagent sessions" 1 resume "$C"
expect_status "a Codex subagent cannot be forked" 1 fork "$C"
check "... and codex is not called" '! grep -q "^fork" "$WORK/codex.log"' "$(cat "$WORK/codex.log")"
"$LETHE" fork "$I" >/dev/null 2>&1
check "fork opens a copy of a Claude session" '[[ $(cat "$WORK/claude.log") == "--resume $I --fork-session" ]]' \
    "$(cat "$WORK/claude.log")"
"$LETHE" fork "$A" >/dev/null 2>&1
check "fork uses codex fork" 'grep -qx "fork $A" "$WORK/codex.log"' "$(cat "$WORK/codex.log")"
out=$("$LETHE" export "$A")
check "export writes the conversation as Markdown" \
    '[[ $out == "# Refactor parser"* && $out == *"## You"* && $out == *"please refactor the Parser"* && $out != *secretword* ]]' "$out"

echo "regressions"
reset_fixture
# shellcheck disable=SC2034 # used in the check below
ids=$("$LETHE" list --ids | sort | tr '\n' ' ')
out=$(cd "$PROJ" && "$LETHE" list --ids --dir / | sort | tr '\n' ' ')
check "--dir / means every project" '[[ $out == "$ids" ]]' "$out"

Q=44444444-0000-4000-8000-0000000000aa
claude_chat "$Q" 3 "$PROJ" 'user:say "hello" to C:\temp' 'assistant:ok'
expect_ids "--grep finds text with double quotes" "$Q" --grep 'say "hello"'
expect_ids "--grep finds text with backslashes" "$Q" --grep 'C:\temp'

T=55555555-0000-4000-8000-0000000000bb
claude_chat "$T" 3 "$PROJ" 'user:<template> is not rendering'
out=$("$LETHE" export "$T")
check "a prompt starting with < is the user's text" '[[ $out == *"<template> is not rendering"* ]]' "$out"
expect_ids "... and the session is not empty" "$H" --empty --claude
out=$("$LETHE" list --claude --json | jq -r --arg id "$T" '.[] | select(.id == $id) | .title')
check "... and it is the title" '[[ $out == "<template> is not rendering" ]]' "$out"

X=66666666-0000-4000-8000-0000000000cc
claude_chat "$X" 3 "$PROJ" $'user:fix it \e]0;TITLE\a now' $'assistant:done \e]52;c;cHduZWQ=\a \e[2J'
out=$("$LETHE" list; "$LETHE" show "$X"; "$LETHE" export "$X")
check "control characters from transcripts never reach the terminal" \
    '[[ $out != *$'"'"'\e'"'"'* && $out != *$'"'"'\a'"'"'* && $out == *"fix it ]0;TITLE now"* ]]' "$(printf '%q' "$out")"
Y=99999999-0000-4000-8000-0000000000ee
codex_session "$Y" 5 0 cli openai "$PROJ" 'Esc title' 'fix it \u001b]0;CTITLE\u0007 now \u001b]52;c;cHduZWQ=\u0007'
out=$("$LETHE" show "$Y"; "$LETHE" export "$Y")
check "... nor from Codex transcripts" \
    '[[ $out != *$'"'"'\e'"'"'* && $out != *$'"'"'\a'"'"'* && $out == *"fix it ]0;CTITLE now"* ]]' "$(printf '%q' "$out")"
"$LETHE" delete -y "$X" >/dev/null 2>&1
out=$("$LETHE" trash)
check "... nor from the trash list" '[[ $out != *$'"'"'\e'"'"'* && $out == *"fix it ]0;TITLE now"* ]]' "$(printf '%q' "$out")"
entry=$(echo "$TRASH"/claude-"$X".*)
# internal_resume clears the screen (\e[H\e[2J) on purpose: only OSC and BEL are refused.
out=$("$LETHE" __resume "trash:${entry##*/}" </dev/null 2>&1)
check "... nor from Ctrl-R in the trash" \
    '[[ $out != *$'"'"'\e]'"'"'* && $out != *$'"'"'\a'"'"'* && $out == *"restored: fix it ]0;TITLE now"* && -f $CPROJ/$X.jsonl ]]' "$(printf '%q' "$out")"

Z=77777777-0000-4000-8000-0000000000dd
claude_chat "$Z" 3 "$PROJ" 'user:first prompt' 'assistant:first reply'
jq -cn '{type: "user", uuid: "z-sum", parentUuid: null, logicalParentUuid: "'"$Z"'-2", isCompactSummary: true,
         isVisibleInTranscriptOnly: true, cwd: "/x", timestamp: "2026-01-01T10:00:00.000Z",
         message: {role: "user", content: "This session is being continued from a previous conversation"}}' >>"$CPROJ/$Z.jsonl"
jq -cn '{type: "user", uuid: "z-3", parentUuid: "z-sum", cwd: "/x", timestamp: "2026-01-01T10:00:00.000Z",
         message: {role: "user", content: "after compaction"}}' >>"$CPROJ/$Z.jsonl"
set_mtime "$(($(date +%s) - 3 * 86400))" "$CPROJ/$Z.jsonl"
out=$("$LETHE" export "$Z")
check "compaction summaries are not shown as the user's messages" \
    '[[ $out != *"being continued"* && $out == *"first prompt"* && $out == *"after compaction"* ]]' "$out"
expect_ids "... nor searched" "" --grep "being continued"

expect_status "trash empty refuses filters it would ignore" 2 trash empty --newer-than 1d -n
expect_status "... --dir too" 2 trash empty --dir / -n
"$LETHE" delete -y "$G" >/dev/null 2>&1
out=$("$LETHE" trash empty --older-than 1d -n)
check "trash empty --older-than says when nothing is old enough" '[[ $out == *"No session in the trash"*"1 in the trash"* ]]' "$out"

reset_fixture
# A PATH without any codex.
nocodex=""
IFS=: read -ra dirs <<<"$PATH"
for dir in "${dirs[@]}"; do [[ $dir == "$WORK/bin" || -x $dir/codex ]] || nocodex+=${nocodex:+:}$dir; done
mkdir -p "$WORK/bin-nocodex" && cp "$WORK/bin/claude" "$WORK/bin-nocodex/"
out=$(PATH=$WORK/bin-nocodex:$nocodex "$LETHE" delete -n "$G" 2>&1)
check "deleting Claude sessions does not need codex" '[[ $out == *"Delete 1 session"* ]]' "$out"
out=$(PATH=$WORK/bin-nocodex:$nocodex "$LETHE" delete -n "$A" 2>&1) || true
check "... Codex sessions do, with a clear message" '[[ $out == *"codex is not installed"* ]]' "$out"

V1=01a02791-0000-7000-8000-000000000001 V2=01a02791-1111-7000-8000-000000000002
codex_session "$V1" 3 0 cli openai "$PROJ" "First twin" "one"
codex_session "$V2" 3 0 cli openai "$PROJ" "Second twin" "two"
mkdir -p "$WORK/export" && printf 'active\n' >"$WORK/export/branches"
(cd "$WORK/export" && for v in "$V1" "$V2"; do LETHE_STATE=$WORK/export "$LETHE" __export "$v" </dev/null >/dev/null 2>&1; done)
out=$(cd "$WORK/export" && ls lethe-*.md | tr '\n' ' ')
check "Ctrl-E exports sessions whose ids share 8 characters" '[[ $out == "lethe-01a02791-0000.md lethe-01a02791-1111.md " ]]' "$out"
printf 'my notes\n' >"$WORK/export/lethe-01a02791-0000.md"
out=$(cd "$WORK/export" && LETHE_STATE=$WORK/export "$LETHE" __export "$V1" </dev/null 2>&1)
check "Ctrl-E never overwrites an existing export" \
    '[[ $(<"$WORK/export/lethe-01a02791-0000.md") == "my notes" && $out == *"already exists; nothing written."* ]]' "$out"
out=$(LETHE_STATE=$WORK/export "$LETHE" __preview "$V2" | sed -n 4p)
check "... and the preview shows an id that can be used" '[[ $out == *"· 01a02791-1111" ]]' "$out"

out=$("$LETHE" delete -n "$A" "$E")
check "the plan says when subagents are included, even with a protected session" \
    '[[ $out == *"Includes subagent sessions"* ]]' "$out"
out=$("$LETHE" archive -n "$A" "$H")
check "... and with a Claude session in an archive" '[[ $out == *"Includes subagent sessions"* ]]' "$out"

expect_status "a duration out of range is refused" 2 list --older-than 999999y
# Characters are counted as such only in a UTF-8 locale (bare containers use C).
if [[ $(locale charmap 2>/dev/null) == UTF-8 ]]; then
    out=$(bash -c 'source <(sed "s/^main \"\$@\"\$//" "$1"); fit a "プロジェクト" 16; fit b "日本語のテスト 🚀 emoji long" 20; printf "[%s][%s]" "$a" "$b"' _ "$LETHE")
    check "columns count wide characters twice" '[[ $out == "[プロジェクト    ][日本語のテスト 🚀 e…]" ]]' "$out"
fi

if [[ $(uname -s) == Linux ]]; then
    out=$(STAT_KIND=gnu bash -c 'source <(sed "s/^main \"\$@\"\$//" "$1"); STAT_KIND=gnu; file_stats "$2" -name "*.jsonl" | wc -l' _ "$LETHE" "$CPROJ")
    check "file sizes and dates without find -printf (busybox)" '[[ $out == $(find "$CPROJ" -name "*.jsonl" | wc -l) ]]' "$out"
fi

reset_fixture
B_FILE=$(codex_file "$B" 0)
sqlite3 "$DB" "UPDATE threads SET updated_at = recency_at WHERE id = '$B';"
set_mtime "$(($(date +%s) - 7200))" "$B_FILE"
expect_ids "--older-than sees a Codex transcript written after the index" "$A $C $D $F $G $H $I" --older-than 1d
expect_ids "--newer-than too" "$B $E" --newer-than 1d
out=$("$LETHE" show "$B" | sed -n 4p)
listed=$("$LETHE" list --json "$B" | jq -r '.[0].last_activity | fromdate | strflocaltime("%Y-%m-%d %H:%M")')
check "show gives the date of the transcript, like list" '[[ $out == *"→ $listed"* && $listed == "$(date "+%Y-%m-%d")"* ]]' "$out (list: $listed)"
sqlite3 "$DB" "UPDATE threads SET updated_at = $(date +%s) WHERE id = '$B';"
set_mtime "$(date +%s)" "$B_FILE"
expect_ids "a transcript moved by archive/unarchive is not activity" "$E" --recent

reset_fixture
"$LETHE" archive -y "$A" >/dev/null 2>&1
"$LETHE" unarchive -y "$A" >/dev/null 2>&1
check "archive then unarchive brings the subagents back" '! archived "$A" && ! archived "$C"'

sqlite3 "$DB" "ALTER TABLE threads ADD COLUMN is_pinned INTEGER NOT NULL DEFAULT 0; UPDATE threads SET is_pinned = 1 WHERE id = '$D';"
out=$("$LETHE" delete -n --older-than 1d --codex)
check "pinned Codex sessions are kept by cleanups" '[[ $out == *"pinned in Codex"* && $(sed -n "/^Delete/,/^Skipped/p" <<<"$out") != *"Old idea"* ]]' "$out"
out=$("$LETHE" delete -n "$D")
check "... and changed when named" '[[ $(sed -n "/^Delete/,/^$/p" <<<"$out") == *"Old idea"* ]]' "$out"
check "... and shown" '"$LETHE" list --json | jq -e "map(select(.id == \"$D\"))[0].pinned" >/dev/null && [[ $("$LETHE" list --archived) == *"pinned · "* ]]'
out=$("$LETHE" delete -n --force --older-than 1d --codex)
check "--force lifts only the 10-minute rule: pinned Codex sessions are kept" \
    '[[ $out == *"pinned in Codex"* && $(sed -n "/^Delete/,/^Skipped/p" <<<"$out") != *"Old idea"* ]]' "$out"
sqlite3 "$DB" "UPDATE threads SET is_pinned = 1 WHERE id = '$C';"
out=$("$LETHE" delete -n --force --older-than 1d --codex)
sqlite3 "$DB" "UPDATE threads SET is_pinned = 0 WHERE id = '$C';"
check "... nor the tree of a pinned subagent" \
    '[[ $out == *"part of a subagent tree with a protected session"* && $(sed -n "/^Delete/,/^Skipped/p" <<<"$out") != *"Refactor parser"* ]]' "$out"
out=$("$LETHE" delete -n --all)
check "--all names nothing: pinned Codex sessions are kept" \
    '[[ $out == *"pinned in Codex"* && $(sed -n "/^Delete/,/^Skipped/p" <<<"$out") != *"Old idea"* ]]' "$out"

sqlite3 "$DB" "UPDATE threads SET cwd = '/' WHERE id = '$D';"
out=$("$LETHE" list --archived | sed -n 2p)
check "a session started in / shows / as its project" '[[ $out =~ [0-9BKM]\ +/\ +pinned ]]' "$out"

reset_fixture
printf 'z\n' >"$WORK/on-delete-rm.target"
printf '%s' "$CPROJ/$H.jsonl" >"$WORK/on-delete-rm"
set_mtime "$(($(date +%s) - 30 * 86400))" "$CPROJ/$H.jsonl"
out=$("$LETHE" delete -y "$A" "$H" 2>&1)
check "a session removed by someone else is not reported as trashed" \
    '[[ $out == *"1 session(s) were already deleted"* && $out != *"moved 1 to the trash"* ]]' "$out"

reset_fixture
mkdir -p "$WORK/st"
printf 'all\n' >"$WORK/st/agent"; printf 'active\n' >"$WORK/st/status"; printf 'recent\n' >"$WORK/st/sort"
printf 'all\n' >"$WORK/st/filter"; : >"$WORK/st/grep"; : >"$WORK/st/dir"; printf 'full\n' >"$WORK/st/keys"
printf 'active\n' >"$WORK/st/branches"; printf 'conversation\n' >"$WORK/st/panel"
st() { LETHE_STATE=$WORK/st LETHE_FILTERS=${2:-} "$LETHE" __state "$1"; }
rows() { LETHE_STATE=$WORK/st LETHE_FILTERS=${1:-} "$LETHE" __rows | cut -f 1 | sort | tr '\n' ' '; }
check "the picker says unarchived, not active" '[[ $(st prompt) == *unarchived* && $(st footer) == *"status: unarchived"* ]]' "$(st prompt)"
printf 'all\n' >"$WORK/st/status"
out=$(st prompt "--dir $(printf %q "$PROJ") --older-than 1y")
check "the prompt shows the filters of the command line" '[[ $out == *proj* && $out == *"idle 1y+"* ]]' "$out"
printf 'all\n' >"$WORK/st/status"; printf 'idle30\n' >"$WORK/st/filter"
check "picker: Ctrl-F idle 30 days leaves out a session idle for 20 days" '[[ $(rows) == *"$A"* && $(rows) != *"$I"* ]]' "$(rows)"
printf 'idle90\n' >"$WORK/st/filter"
check "... and idle 90 days one idle for 60 days" '[[ $(rows) == *"$A"* && $(rows) != *"$G"* ]]' "$(rows)"
printf 'idle30\n' >"$WORK/st/filter"
check "Ctrl-F narrows the command line's --older-than" '[[ $(rows "--older-than 1y") == "" ]]' "$(rows "--older-than 1y")"
out=$(LETHE_STATE=$WORK/st LETHE_FILTERS="--older-than 1y" REINDEX=0 bash -c 'source <(sed "s/^main \"\$@\"\$//" "$1"); choose_lines filter' _ "$LETHE" | perl -pe 's/\e\[[0-9;]*m//g')
check "... and its menu counts with it" '[[ $(grep "^all" <<<"$out") =~ [[:space:]]0[[:space:]] ]]' "$out"
check "the menus have their column titles above the columns" '[[ $(head -n 1 <<<"$out") =~ ^$'"'"'\t'"'"'\ {41}sessions\ {5}size$ ]]' "$(head -n 1 <<<"$out")"
printf 'all\n' >"$WORK/st/filter"
printf '=%s' "$PROJ/sub" >"$WORK/st/dir"
check "Ctrl-W narrows the command line's --dir" '[[ $(rows "--dir $(printf %q "$PROJ")") == "$B " ]]' "$(rows "--dir $PROJ")"
printf '=/home/u/my_project' >"$WORK/st/dir"; printf 'snake_case' >"$WORK/st/grep"
check "the footer keeps underscores" '[[ $(st footer) == *"project: my_project"* && $(st footer) == *"find: snake_case"* ]]' "$(st footer)"
: >"$WORK/st/dir"; : >"$WORK/st/grep"
sqlite3 "$DB" "UPDATE threads SET cwd = '' WHERE id = '$F';"
rm -f "$WORK/st/choose-current"
LETHE_STATE=$WORK/st REINDEX=0 bash -c 'source <(sed "s/^main \"\$@\"\$//" "$1"); choose_lines dir "$2"' _ "$LETHE" "$F" >/dev/null
check "Ctrl-W does not preselect a project for a session without one" '[[ ! -e $WORK/st/choose-current ]]'
printf 'm' >"$WORK/st/grep"
claude_chat "$Q" 3 "$PROJ" 'user:make a **summary** of `main`' 'assistant:I made it'
"$LETHE" list >/dev/null
out=$(NO_COLOR="" LETHE_STATE=$WORK/st FZF_PREVIEW_COLUMNS=70 "$LETHE" __preview "$Q")
check "Ctrl-G marks never break color codes" '[[ $out != *$'"'"'\e[1\e'"'"'* && $out != *$'"'"'\e[36\e'"'"'* ]]' "$(printf '%q' "$out")"
: >"$WORK/st/grep"
printf '#!/bin/sh\ncat >/dev/null\nprintf "%%s" "$LESS"\n' >"$WORK/bin/lesspager" && chmod +x "$WORK/bin/lesspager"
out=$(LESS=-i PAGER=lesspager LETHE_STATE=$WORK/st "$LETHE" __page "$A" </dev/null)
check "Enter keeps colors when LESS is set" '[[ $out == "-i -R" ]]' "$out"
mkdir -p "$WORK/fakeless"
printf '#!/bin/sh\ncat >/dev/null\nprintf "%%s|" "$@"\n' >"$WORK/fakeless/less" && chmod +x "$WORK/fakeless/less"
printf 'needle' >"$WORK/st/grep"
out=$(PAGER="$WORK/fakeless/less -R" LETHE_STATE=$WORK/st "$LETHE" __page "$A" </dev/null)
check "Enter after Ctrl-G opens on the word when PAGER is less with options" '[[ $out == "-R|-i|-p|needle|" ]]' "$out"
: >"$WORK/st/grep"

reset_fixture
ln -s "$PROJ" "$WORK/link"
expect_ids "--dir through a symlink" "$A $B $C $G" --dir "$WORK/link"
if ((EUID != 0)); then
    sqlite3 "$DB" "UPDATE threads SET cwd = '$WORK/locked/inner' WHERE id = '$B';"
    mkdir -p "$WORK/locked/inner" && chmod 000 "$WORK/locked"
    expect_ids "an unreachable project is not an orphan" "" --orphans --codex
    chmod 755 "$WORK/locked"
fi
mkdir -p "$WORK/claude2/projects/-p"
cp "$CPROJ/$G.jsonl" "$WORK/claude2/projects/-p/"
CLAUDE_CONFIG_DIR=$WORK/claude2 "$LETHE" list >/dev/null
"$LETHE" list >/dev/null
check "one index per Claude Code directory" '[[ $(ls "$XDG_CACHE_HOME"/lethe/claude-v9-*.sqlite | wc -l) -eq 2 ]]'
chmod 755 "$XDG_CACHE_HOME/lethe"
(umask 022 && "$LETHE" list >/dev/null)
out=$(ls -ld "$XDG_CACHE_HOME/lethe")
check "the index is not readable by other local accounts" '[[ $out == drwx------* ]]' "$out"

printf '{"display":"secret prompt","sessionId":"%s"}\n{"display":"other","sessionId":"%s"}\n' "$G" "$H" \
    >"$CLAUDE_CONFIG_DIR/history.jsonl"
"$LETHE" delete -y "$G" >/dev/null 2>&1
check "deleting a Claude session takes its prompts out of the history" \
    '! grep -q "secret prompt" "$CLAUDE_CONFIG_DIR/history.jsonl" && grep -q other "$CLAUDE_CONFIG_DIR/history.jsonl"'
if ((EUID != 0)); then
    chmod 555 "$CLAUDE_CONFIG_DIR/session-env"
    "$LETHE" trash restore "${G:0:8}" >/dev/null 2>&1 || true
    chmod 755 "$CLAUDE_CONFIG_DIR/session-env"
    check "a failed restore leaves the session whole in the trash" '[[ ! -e $CPROJ/$G.jsonl ]]'
fi
"$LETHE" trash restore "${G:0:8}" >/dev/null 2>&1
check "... and it can be restored afterwards, prompts included" \
    '[[ -f $CPROJ/$G.jsonl && -d $CLAUDE_CONFIG_DIR/session-env/$G ]] && grep -q "secret prompt" "$CLAUDE_CONFIG_DIR/history.jsonl"'

out=$(bash -c 'source <("$1" completion bash); COMP_WORDS=(lethe export 1234 --all); COMP_CWORD=3; _lethe; echo "${COMPREPLY[*]}"' _ "$LETHE")
check "completion offers --all-branches" '[[ $out == --all-branches ]]' "$out"

# A download cut short (curl writes part of the file, then fails) must leave
# the installed lethe as it was.
H3=$WORK/home-dlfail
mkdir -p "$H3/.local/bin" "$WORK/cutcurl"
printf '#!/bin/sh\necho working\n' >"$H3/.local/bin/lethe"
printf '#!/bin/sh\nwhile [ $# -gt 0 ]; do case $1 in -o) out=$2; shift;; esac; shift; done\nprintf "#!/bin/sh\\nech" >"$out"\nexit 18\n' \
    >"$WORK/cutcurl/curl" && chmod +x "$WORK/cutcurl/curl"
out=$(env -i HOME="$H3" PATH="$WORK/cutcurl:/usr/bin:/bin" SHELL=/bin/bash sh "$ROOT/install.sh" 2>&1) && rc=0 || rc=$?
check "installer: a download cut short keeps the installed lethe" \
    '[[ $rc != 0 && $out == *"Could not download"* && $(<"$H3/.local/bin/lethe") == *"echo working" && ! -e $H3/.local/bin/lethe.tmp ]]' "$out"

H2=$WORK/home-zdot
mkdir -p "$H2/.config/zsh" "$WORK/fakecurl"
printf '#!/bin/sh\nwhile [ $# -gt 0 ]; do case $1 in -o) out=$2; shift;; https:*) echo "$1" >"%s/curl.url";; esac; shift; done\necho "#!/bin/sh" > "$out"\n' \
    "$WORK" >"$WORK/fakecurl/curl" && chmod +x "$WORK/fakecurl/curl"
rc=$H2/.bashrc
[[ $(uname -s) != Darwin ]] || rc=$H2/.bash_profile
printf '# tools in %s/.local/bin/old\n' "$H2" >"$rc"
env -i HOME="$H2" PATH="$WORK/fakecurl:/usr/bin:/bin" SHELL=/bin/bash sh "$ROOT/install.sh" >/dev/null 2>&1
check "installer: a startup file that only mentions the directory gets the PATH line" \
    'grep -qF "export PATH=\"$H2/.local/bin:\$PATH\"" "$rc"'
if command -v zsh >/dev/null 2>&1; then
    printf 'export ZDOTDIR=$HOME/.config/zsh\n' >"$H2/.zshenv"
    env -i HOME="$H2" PATH="$WORK/fakecurl:/usr/bin:/bin" SHELL=/bin/zsh sh "$ROOT/install.sh" >/dev/null 2>&1
    check "installer: zsh with ZDOTDIR" 'grep -qF "$H2/.local/bin" "$H2/.config/zsh/.zshrc"'
fi
H4=$WORK/home-opts
mkdir -p "$H4"
rm -f "$WORK/curl.url"
env -i HOME="$H4" PATH="$WORK/fakecurl:/usr/bin:/bin" SHELL=/bin/bash LETHE_VERSION=v0.7.7 LETHE_BIN="$H4/tools" \
    sh "$ROOT/install.sh" >/dev/null 2>&1 || true
check "installer: LETHE_VERSION and LETHE_BIN are honoured" \
    '[[ $(<"$WORK/curl.url") == */lethe/v0.7.7/lethe && -x $H4/tools/lethe && ! -e $H4/.local/bin/lethe ]]' "$(cat "$WORK/curl.url" 2>&1)"

# A subagent of Codex's multi-agent mode: encrypted messages, readable actions.
SA=01a12160-0000-7000-8000-0000000000ee
codex_session "$SA" 3 0 '{"subagent":{"thread_spawn":{}}}' openai "$PROJ" "" ""
{
    printf '%s\n' '{"type":"response_item","payload":{"type":"agent_message","author":"/root","recipient":"/root/ui","content":[{"type":"input_text","text":"Message Type: NEW_TASK\nTask name: /root/ui\nSender: /root\nPayload:\n"},{"type":"encrypted_content","encrypted_content":"gAAAA"}]}}'
    printf '%s\n' '{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"CommandExecution","command":["/bin/zsh","-lc","cat src/app.py"],"exit_code":0}}}'
    printf '%s\n' '{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"FileChange","changes":{"/p/src/app.py":{}}}}}'
    printf '%s\n' '{"type":"response_item","payload":{"type":"function_call","name":"send_message","arguments":"{\"target\":\"/root\",\"message\":\"gAAAA\"}"}}'
} >>"$(codex_file "$SA" 0)"
set_mtime "$(($(date +%s) - 3 * 86400))" "$(codex_file "$SA" 0)"
out=$("$LETHE" export "$SA")
check "a Codex subagent with encrypted messages shows its commands and edits" \
    '[[ $out == *"## Other agents"*"← task from /root"*"## Codex (subagent: commands and edits)"*"$ cat src/app.py"*"edited /p/src/app.py"*"→ message to /root"* && $out != *"## You"* ]]' "$out"

echo "subagents"
reset_fixture
# A Claude session S that started two subagents (one with a meta file, one without).
S=88888888-0000-4000-8000-0000000000ee
claude_chat "$S" 3 "$PROJ" 'user:audit the cache layer' 'assistant:I will ask a subagent.'
jq -cn --arg s "$S" '{type: "assistant", uuid: "\($s)-3", parentUuid: "\($s)-2", cwd: "/x", timestamp: "2026-01-01T10:00:03.000Z",
    message: {role: "assistant", model: "claude-test-1", content: [{type: "tool_use", name: "Agent", id: "toolu_aaa"}]}}' >>"$CPROJ/$S.jsonl"
jq -cn --arg s "$S" '{type: "user", uuid: "\($s)-4", parentUuid: "\($s)-3", cwd: "/x", timestamp: "2026-01-01T10:00:04.000Z",
    toolUseResult: {agentId: "bbb"}, message: {role: "user", content: [{type: "tool_result", tool_use_id: "toolu_bbb"}]}}' >>"$CPROJ/$S.jsonl"
jq -cn --arg s "$S" '{type: "assistant", uuid: "\($s)-5", parentUuid: "\($s)-4", cwd: "/x", timestamp: "2026-01-01T10:00:05.000Z",
    message: {role: "assistant", model: "claude-test-1", content: [{type: "text", text: "Both reports are in."}]}}' >>"$CPROJ/$S.jsonl"
mkdir -p "$CPROJ/$S/subagents"
sub_chat() { # sub_chat FILE TEXT... : a sidechain transcript
    local file=$1 parent=null n=0 arg
    shift
    for arg; do
        n=$((n + 1))
        jq -cn --arg role "${arg%%:*}" --arg text "${arg#*:}" --arg uuid "${file##*/}-$n" --argjson parent "$parent" \
            '{type: $role, uuid: $uuid, parentUuid: $parent, isSidechain: true, cwd: "/x", timestamp: "2026-01-01T10:00:0\($uuid[-1:]).000Z",
              message: (if $role == "user" then {role: "user", content: $text}
                        else {role: "assistant", model: "claude-test-1", content: [{type: "text", text: $text}]} end)}'
        parent="\"${file##*/}-$n\""
    done >"$file"
}
sub_chat "$CPROJ/$S/subagents/agent-aaa.jsonl" 'user:check the eviction policy' 'assistant:The eviction uses zanzibar timestamps.'
printf '{"agentType":"general-purpose","description":"Audit eviction","model":"opus","effort":"high","toolUseId":"toolu_aaa"}' \
    >"$CPROJ/$S/subagents/agent-aaa.meta.json"
sub_chat "$CPROJ/$S/subagents/agent-bbb.jsonl" 'user:check the keys' 'assistant:Keys are fine.'
set_mtime "$(($(date +%s) - 3 * 86400))" "$CPROJ/$S.jsonl"
out=$("$LETHE" show "$S")
check "show: a session's subagents in its header, not their text" \
    '[[ $out == *"2 subagents: « Audit eviction », subagent ("* && $out != *zanzibar* ]]' "$out"
check "show: where a subagent was started" '[[ $out == *"Both reports"* && $out == *"↳ subagent « Audit eviction »"* ]]' "$out"
out=$("$LETHE" show "$S" --subagents)
check "show --subagents: their conversations, labelled" \
    '[[ $out == *"── general-purpose · opus/high · « Audit eviction »"* && $out == *"Claude → subagent"* && $out == *zanzibar* && $out == *"Keys are fine"* ]]' "$out"
out=$("$LETHE" export "$S" --subagents)
check "export --subagents" '[[ $out == *"# Subagent: general-purpose"* && $out == *"## Task (from Claude)"* && $out == *"## Claude (subagent)"* && $out == *"_↳ subagent « Audit eviction »"* ]]' "$out"
expect_ids "--grep finds a session by what its subagents wrote" "$S" --grep zanzibar
mkdir -p "$WORK/st"
for f in agent status filter; do printf 'all\n' >"$WORK/st/$f"; done
printf 'recent\n' >"$WORK/st/sort"; : >"$WORK/st/grep"; : >"$WORK/st/dir"; printf 'full\n' >"$WORK/st/keys"
printf 'active\n' >"$WORK/st/branches"; printf 'conversation\n' >"$WORK/st/panel"; printf 'hidden\n' >"$WORK/st/subagents"
printf 'zanzibar' >"$WORK/st/grep"
out=$(NO_COLOR=1 LETHE_STATE=$WORK/st "$LETHE" __preview "$S")
check "Ctrl-G: the preview counts the subagents' matches, even folded" '[[ $out == *"1 of "*" · 1 in subagents, Alt-S shows them"* ]]' "$out"
: >"$WORK/st/grep"
printf 'shown\n' >"$WORK/st/subagents"
rows=$(LETHE_STATE=$WORK/st "$LETHE" __rows | cut -f 1)
check "picker: Alt-S unfolds the subagents under their session" '[[ $rows == *"$S"$'"'"'\n'"'"'"sub:$S/aaa"$'"'"'\n'"'"'"sub:$S/bbb"* ]]' "$rows"
out=$(NO_COLOR=1 LETHE_STATE=$WORK/st FZF_PREVIEW_COLUMNS=80 "$LETHE" __preview "sub:$S/aaa")
check "picker: a Claude subagent's own preview" '[[ $out == *"Audit eviction"* && $out == *zanzibar* && $out != *"Keys are fine"* ]]' "$out"
out=$(LETHE_STATE=$WORK/st "$LETHE" __preview "sub:$S/../../etc" 2>&1)
check "picker: a malformed subagent id reads nothing" '[[ -z $out ]]' "$out"
(cd "$WORK" && LETHE_STATE=$WORK/st "$LETHE" __export "sub:$S/aaa" </dev/null >/dev/null 2>&1)
check "picker: Ctrl-E on a subagent exports it alone" 'grep -q zanzibar "$WORK"/lethe-88888888-aaa.md && ! grep -q "Keys are fine" "$WORK"/lethe-88888888-aaa.md'
printf 'my notes\n' >"$WORK/lethe-88888888-aaa.md"
out=$(cd "$WORK" && LETHE_STATE=$WORK/st "$LETHE" __export "sub:$S/aaa" </dev/null 2>&1)
check "picker: Ctrl-E never overwrites a subagent's export" \
    '[[ $(<"$WORK/lethe-88888888-aaa.md") == "my notes" && $out == *"already exists; nothing written."* ]]' "$out"
out=$(LETHE_STATE=$WORK/st "$LETHE" __action delete "sub:$S/aaa" </dev/null 2>&1)
check "picker: Ctrl-D on a subagent explains and changes nothing" '[[ $out == *"lives inside its session"* && -f $CPROJ/$S.jsonl ]]' "$out"
out=$(LETHE_STATE=$WORK/st "$LETHE" __resume "sub:$S/aaa" </dev/null 2>&1)
check "picker: Ctrl-R on a subagent names its session" '[[ $out == *"cannot be resumed"* && $out == *"$S"* && ! -s $WORK/claude.log ]]' "$out"
out=$(FZF_SELECT_COUNT=2 LETHE_STATE=$WORK/st "$LETHE" __marked "sub:$S/aaa" "$S")
check "picker: marked subagents are not counted" '[[ $out == " 1 marked ·"* ]]' "$out"
# The cache sees a new subagent without its session changing.
sub_chat "$CPROJ/$S/subagents/agent-ccc.jsonl" 'user:late task' 'assistant:late answer'
check "a subagent added later is seen" '[[ $("$LETHE" show "$S") == *"3 subagents"* ]]'
# Unsafe files are not read.
ln -s "$CPROJ/$G.jsonl" "$CPROJ/$S/subagents/agent-ddd.jsonl"
printf 'not json' >"$CPROJ/$S/subagents/agent-ccc.meta.json"
out=$("$LETHE" show "$S" --subagents)
check "subagents: a symbolic link is not read, a bad meta file is not fatal" \
    '[[ $out == *"3 subagents"* && $out != *"how should we cache"* && $out == *"late answer"* ]]' "$out"

# Codex: A spawned C; add D2 (a grandchild, encrypted) and C2 (a second child).
C2=cccccccc-0000-4000-8000-0000000000c2 D2=dddddddd-0000-4000-8000-0000000000d2
codex_session "$C2" 100 0 '{"subagent":{}}' openai "$WORK/other" "" "second child"
codex_session "$D2" 100 0 '{"subagent":{}}' openai "$PROJ" "" ""
printf '%s\n' '{"type":"response_item","payload":{"type":"agent_message","author":"/root/x","recipient":"/root/x/y","content":[{"type":"input_text","text":"Message Type: NEW_TASK\nPayload:\n"}]}}' \
    '{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"CommandExecution","command":["sh","-c","make check"],"exit_code":0}}}' \
    >>"$(codex_file "$D2" 0)"
sqlite3 "$DB" "UPDATE threads SET agent_nickname = 'Noether', preview = '' WHERE id = '$C2';
               UPDATE threads SET agent_nickname = 'Hume', preview = '' WHERE id = '$D2';
               INSERT INTO thread_spawn_edges VALUES ('$A', '$C2', 'open'), ('$C', '$D2', 'open');"
out=$("$LETHE" list --codex --subagents)
check "list --subagents: the tree, children in launch order" \
    '[[ $out == *"▾ Refactor parser"*"├─ Kepler"*"│  └─ Hume"*"└─ Noether"* ]]' "$out"
check "... each child keeps its own project" '[[ $(grep Noether <<<"$out") == *" other "* ]]'
out=$("$LETHE" list --codex)
check "list: folded trees, with the size of the whole tree" '[[ $out == *"▸ Refactor parser · 2 subagents"* && $out != *Hume* ]]' "$out"
check "list --ids and --json stay flat" '[[ $("$LETHE" list --codex --ids | wc -l) -eq 8 && $("$LETHE" list --codex --json | jq length) -eq 8 ]]'
out=$("$LETHE" show "$A" --subagents)
check "show --subagents (Codex): the whole tree, each transcript read on its own" \
    '[[ $out == *"subagent Kepler"* && $out == *"subagent Hume"* && $out == *"$ make check"* && $out == *"please refactor the Parser"* ]]' "$out"
out=$("$LETHE" show "$C")
check "show: the session that spawned a subagent" '[[ $out == *"spawned by aaaaaaaa"*"Refactor parser"* ]]' "$out"
check "list --json: parent and subagents" \
    '"$LETHE" list --json | jq -e --arg a "$A" --arg c "$C" "(map(select(.id == \$c))[0].parent == \$a) and (map(select(.id == \$a))[0].subagents.count == 2)" >/dev/null'
out=$("$LETHE" stats)
check "stats: the subagents line" '[[ $out == *"subagents (in "* ]]' "$out"
# A filter that keeps a child but not its parent: the parent in context.
out=$("$LETHE" list --codex --grep "second child")
check "a subagent found alone comes with its parent, dim" '[[ $out == *"▾ Refactor parser · 1 of 2 subagents"*"└─ Noether"* && $out == *"1 session(s)"* ]]' "$out"
check "... and tagged as context, not only dim (NO_COLOR)" \
    '[[ $(grep "Refactor parser" <<<"$out") == *"context · ▾ Refactor parser"* && $(grep Noether <<<"$out") != *"context · "* ]]' "$out"
printf 'second child' >"$WORK/st/grep"; printf 'hidden\n' >"$WORK/st/subagents"
rows=$(LETHE_STATE=$WORK/st "$LETHE" __rows | cut -f 1 | tr '\n' ' ')
check "picker: the parent of a subagent found alone is a ctx: row" '[[ $rows == "ctx:$A $C2 " ]]' "$rows"
: >"$WORK/st/grep"
out=$(LETHE_STATE=$WORK/st "$LETHE" __action delete "ctx:$A" </dev/null 2>&1)
check "picker: Ctrl-D on a context row changes nothing" '[[ $out == *"Nothing to do"* ]] && codex_exists "$A"' "$out"
# Subagent alone: deletable, not resumable.
out=$("$LETHE" delete -n "$C2")
check "a Codex subagent can be deleted alone" '[[ $(sed -n "/^Delete/,/^$/p" <<<"$out") == *Noether* && $(sed -n "/^Delete/,/^$/p" <<<"$out") != *"Refactor parser"* ]]' "$out"
expect_status "a Codex subagent cannot be resumed" 1 resume "$C2"
# Grandchildren: D2 (spawned by C, spawned by A), last written 100 days ago so
# that the 10-minute rule does not protect it. Dry runs: D2 is used below.
set_mtime "$(($(date +%s) - 100 * 86400))" "$(codex_file "$D2" 0)"
out=$("$LETHE" delete -n "$A")
check "deleting a session plans its grandchild subagents too" '[[ $(sed -n "/^Delete/,/^$/p" <<<"$out") == *Hume* ]]' "$out"
exec 9<"$(codex_file "$A" 0)"
out=$("$LETHE" delete -n "$D2" 2>&1) || true
exec 9<&-
check "a grandchild of an open Codex session is protected" '[[ $out == *"spawned by a session that is open"* && $out != *"Delete 1"* ]]' "$out"
# Parent gone, and a cycle of edges.
sqlite3 "$DB" "DELETE FROM threads WHERE id = '$A';"
out=$("$LETHE" list --codex)
check "parent gone: the subagent at the top level, tagged" '[[ $out == *"parent gone · "* ]]' "$out"
sqlite3 "$DB" "UPDATE thread_spawn_edges SET parent_thread_id = '$D2' WHERE child_thread_id = '$C';"
out=$("$LETHE" list --codex --subagents --ids | sort | tr '\n' ' ')
check "a cycle of edges loses no session" '[[ $("$LETHE" list --codex --subagents | grep -c -e Kepler -e Hume) -eq 2 ]]' "$("$LETHE" list --codex --subagents)"
out=$("$LETHE" list --codex)
check "... folded too" '[[ $(grep -c -e Kepler -e Hume <<<"$out") -ge 1 && $out == *"7 session(s)"* ]]' "$out"
# Width: the rows of a deep tree fit 80 columns.
out=$(bash -c 'source <(sed "s/^main \"\$@\"\$//" "$1"); NO_COLOR=1; setup_colors
    for t in "│  │  └─ " "" ; do format_row codex 0 0 "2026-01-01 00:00" subagent 1000 /x "A very long subagent title that goes on" "" 20 0 0 "$t$US" child; echo "$REPLY"; done
    format_row codex 0 0 "2026-01-01 00:00" subagent 1000 /x "A very long title" "" 20 0 0 "" gone; echo "$REPLY"' _ "$LETHE" | perl -CSD -ne 'print if length > 81')
check "tree rows fit 80 columns" '[[ -z $out ]]' "$out"
# The terminal's base blue and gray fade into dark backgrounds, its cyan,
# yellow and green into light ones: these use fixed 256-color shades.
out=$(bash -c 'source <(sed "s/^main \"\$@\"\$//" "$1"); NO_COLOR=""; setup_colors always
    printf "%q\n" "$C_DIM" "$C_BLUE" "$C_CYAN" "$C_YELLOW" "$C_GREEN"' _ "$LETHE")
check "project, dimmed text, ages, matches and results stay readable on dark and light" \
    '[[ $(grep -c "\[38;5;[0-9]*m" <<<"$out") == 5 ]]' "$out"

# Only the prompts of the deleted session leave the history, not those that name it.
reset_fixture
printf '{"display":"of G","sessionId":"%s"}\n{"display":"look at session %s","sessionId":"%s"}\n' "$G" "$G" "$H" \
    >"$CLAUDE_CONFIG_DIR/history.jsonl"
"$LETHE" delete -y "$G" >/dev/null 2>&1
check "a prompt of another session that names the deleted one stays in the history" \
    'grep -q "look at session" "$CLAUDE_CONFIG_DIR/history.jsonl" && ! grep -q "of G" "$CLAUDE_CONFIG_DIR/history.jsonl"'

# A rewrite cut short (disk full): the history stays whole, and no copy of its
# prompts goes to the trash.
reset_fixture
printf '{"display":"of G","sessionId":"%s"}\n' "$G" >"$CLAUDE_CONFIG_DIR/history.jsonl"
for n in 1 2 3; do printf '{"display":"keep %d","sessionId":"x"}\n' "$n"; done >>"$CLAUDE_CONFIG_DIR/history.jsonl"
mkdir -p "$WORK/shortgrep"
printf '#!/bin/sh\nif [ "$1" = -avF ]; then %s "$@" | head -n 1; exit 0; fi\nexec %s "$@"\n' \
    "$(command -v grep)" "$(command -v grep)" >"$WORK/shortgrep/grep" && chmod +x "$WORK/shortgrep/grep"
out=$(PATH=$WORK/shortgrep:$PATH "$LETHE" delete -y "$G" 2>&1) || true
check "a history rewrite cut short leaves the history whole" \
    '[[ ! -e $CPROJ/$G.jsonl && $(wc -l <"$CLAUDE_CONFIG_DIR/history.jsonl") -eq 4 && -z $(find "$TRASH" -name history.jsonl) ]] && grep -q "keep 3" "$CLAUDE_CONFIG_DIR/history.jsonl"' "$out"

# A NUL byte (a pasted log) must not make grep take a file for binary.
reset_fixture
{ printf '{"display":"keep me","sessionId":"other"}\n'; printf '{"display":"pasted \000 log","sessionId":"other2"}\n'
  printf '{"display":"bye","sessionId":"%s"}\n' "$H"; } >"$CLAUDE_CONFIG_DIR/history.jsonl"
"$LETHE" delete -y "$H" >/dev/null 2>&1
check "a NUL byte in the prompt history does not empty it" \
    '[[ $(wc -l <"$CLAUDE_CONFIG_DIR/history.jsonl") -eq 2 ]] && grep -aq "keep me" "$CLAUDE_CONFIG_DIR/history.jsonl" && ! grep -aq "\"bye\"" "$CLAUDE_CONFIG_DIR/history.jsonl"'
N=99999999-0000-4000-8000-0000000000ab
claude_chat "$N" 3 "$PROJ" 'user:first prompt' 'assistant:first answer' 'user:second prompt' 'assistant:last answer'
perl -pi -e 's/first answer/first \\u0000 answer/; s/"first answer"/"first answer"/' "$CPROJ/$N.jsonl"
printf '\000\n' >>"$CPROJ/$N.jsonl"
set_mtime "$(($(date +%s) - 3 * 86400))" "$CPROJ/$N.jsonl"
check "a transcript with a NUL byte is read entirely" '[[ $("$LETHE" export "$N" | grep -c "^## ") -eq 4 ]]' "$("$LETHE" export "$N")"

# A Claude session that moved to another directory: its project is where it is now.
M=99999999-0000-4000-8000-0000000000cd
claude_chat "$M" 3 "$WORK/other" 'user:start here' 'assistant:ok'
jq -cn --arg cwd "$PROJ" '{type: "user", uuid: "m-3", parentUuid: null, cwd: $cwd, timestamp: "2026-01-02T10:00:00.000Z",
    message: {role: "user", content: "now over there"}}' >>"$CPROJ/$M.jsonl"
set_mtime "$(($(date +%s) - 3 * 86400))" "$CPROJ/$M.jsonl"
expect_ids "a session that moved belongs to the project it is in now" "$M" --dir "$PROJ" --claude --grep "over there"
expect_ids "... not to the one it started in" "" --dir "$WORK/other" --claude --grep "over there"

# Codex 0.163 compresses old transcripts: rollout-*.jsonl.zst, index unchanged.
if command -v zstd >/dev/null 2>&1; then
    reset_fixture
    zstd -q --rm "$(codex_file "$A" 0)"
    expect_ids "a compressed Codex transcript is not missing" "$F" --missing
    out=$("$LETHE" export "$A")
    check "... it can be read" '[[ $out == *"please refactor the Parser"* ]]' "$out"
    expect_ids "... and searched" "$A $G" --grep PARSER
    # A zstd that counts its runs: a session found by a message in clear is not
    # decompressed again to be read in full.
    mkdir -p "$WORK/countzstd"
    printf '#!/bin/sh\necho run >>"%s"\nexec "%s" "$@"\n' "$WORK/countzstd/runs" "$(command -v zstd)" >"$WORK/countzstd/zstd"
    chmod +x "$WORK/countzstd/zstd"
    "$LETHE" list --ids >/dev/null
    : >"$WORK/countzstd/runs"
    PATH=$WORK/countzstd:$PATH "$LETHE" list --ids --grep zzqx-nowhere >/dev/null
    miss=$(wc -l <"$WORK/countzstd/runs")
    : >"$WORK/countzstd/runs"
    PATH=$WORK/countzstd:$PATH "$LETHE" list --ids --grep PARSER >/dev/null
    hit=$(wc -l <"$WORK/countzstd/runs")
    check "... a compressed transcript found by its text is decompressed once, as one that is not" \
        '((hit == miss))' "found: $hit runs, not found: $miss runs"
    out=$("$LETHE" delete -n --missing)
    check "... and delete --missing leaves it alone" '[[ $out != *"Refactor parser"* ]]' "$out"
    exec 9<"$(codex_file "$A" 0).zst"
    out=$("$LETHE" delete -n "$A")
    exec 9<&-
    check "... and it is protected while open" '[[ $out == *"open in a running agent"* ]]' "$out"
    # A PATH like this one, without zstd: the directories holding it are replaced
    # by copies made of links to everything else.
    nozstd=""
    IFS=: read -ra dirs <<<"$PATH"
    for dir in "${dirs[@]}"; do
        if [[ -x $dir/zstd ]]; then
            mkdir -p "$WORK/nozstd$dir"
            for tool in "$dir"/*; do
                [[ ${tool##*/} == zstd* || ${tool##*/} == unzstd ]] || ln -sf "$tool" "$WORK/nozstd$dir/"
            done
            dir=$WORK/nozstd$dir
        fi
        nozstd+=${nozstd:+:}$dir
    done
    out=$(PATH=$nozstd "$LETHE" list --missing --ids)
    check "without zstd, a compressed transcript is still not missing" '[[ $out == "$F" ]]' "$out"
    out=$(PATH=$nozstd "$LETHE" show "$A" 2>&1)
    check "... and show says how to read it" '[[ $out == *"install zstd"* ]]' "$out"
fi

echo "audit: selection and search"
reset_fixture
K1=a1000000-0000-4000-8000-000000000001 K2=a2000000-0000-4000-8000-000000000002
claude_chat "$K1" 0 "$PROJ" 'user:MATCHWORD recent' 'assistant:ok'
claude_chat "$K2" 3 "$PROJ" 'user:unrelated idle' 'assistant:ok'
expect_ids "--idle --grep never selects another session" "" --idle --grep MATCHWORD --claude
expect_ids "--recent --grep finds the session itself" "$K1" --recent --grep MATCHWORD --claude
out=$("$LETHE" delete -n --idle --grep MATCHWORD)
check "... and a delete plan stays empty" '[[ $out == "No matching sessions." ]]' "$out"
K3=a3000000-0000-4000-8000-000000000003
claude_chat "$K3" 3 "$PROJ" 'user:<div>UNIQUEHTML</div>'
expect_ids "a whole HTML snippet is the user's text: searched" "$K3" --grep UNIQUEHTML
expect_ids "... and the session is not empty" "$H" --empty --claude
K4=a4000000-0000-4000-8000-000000000004 K5=a5000000-0000-4000-8000-000000000005
claude_chat "$K4" 3 "$PROJ" 'user:real prompt' 'assistant:ok' 'user:[Request interrupted by user]'
out=$("$LETHE" export "$K4")
check "an interruption notice is not a message from the user" '[[ $out != *"Request interrupted"* && $out == *"real prompt"* ]]' "$out"
expect_ids "... nor searched" "" --grep "Request interrupted"
claude_chat "$K5" 3 "$PROJ" 'user:[Request interrupted by user]'
expect_ids "... and alone it leaves the session empty" "$H $K5" --empty --claude
K6=a6000000-0000-4000-8000-000000000006
claude_chat "$K6" 3 "$PROJ" 'user:parent work' 'assistant:ok'
mkdir -p "$CPROJ/$K6/subagents" && printf '{"type":"user","isSidechain":true,"uuid":"s","message":{"role":"user","content":"t"}}\n' >"$CPROJ/$K6/subagents/agent-a.jsonl"
expect_ids "recent subagent activity makes its session recent" "$E $K1 $K6" --recent
out=$("$LETHE" delete -n "$K6")
check "... and protects it" '[[ $out == *"active in the last 10 minutes"* ]]' "$out"

echo "audit: injection"
reset_fixture
sqlite3 "$DB" "UPDATE threads SET title = 'evil' || char(31) || 'PATH' || char(31) || 'BASH_VERSINFO[\$(touch $WORK/pwned)0]' WHERE id = '$B';"
out=$("$LETHE" list --codex 2>&1); "$LETHE" stats >/dev/null 2>&1; "$LETHE" list --json >/dev/null 2>&1
check "the field separator in a Codex title stays in the title" '[[ ! -e $WORK/pwned && $out == *"evil PATH"* && $out == *"Run tests"* || ! -e $WORK/pwned && $out == *"evil"* ]]' "$out"
out=$(bash -c 'source <(sed "s/^main \"\$@\"\$//" "$1"); init; query "SELECT $(flat title) FROM sessions WHERE id = '"'"'$2'"'"';"' _ "$LETHE" "$B")
check "... flat() removes it for every SQLite version" '[[ $out == "evil PATH "* ]]' "$(printf '%q' "$out")"
reset_fixture
K7=a7000000-0000-4000-8000-000000000007
claude_chat "$K7" 3 "$PROJ" 'user:parent' 'assistant:ok'
mkdir -p "$CPROJ/$K7/subagents"
jq -cn --arg t "2026"$'\n'"z', 'f', 0, 0, '', '', '', '', ''); SELECT writefile('$WORK/written','x'); --" \
    '{type: "user", isSidechain: true, uuid: "s", timestamp: $t, message: {role: "user", content: "t"}}' >"$CPROJ/$K7/subagents/agent-a.jsonl"
status=0
out=$("$LETHE" list 2>&1) || status=$?
check "a subagent timestamp never reaches the index script" '[[ ! -e $WORK/written ]] && ((status == 0)) && [[ $out == *"parent"* ]]' "$out"
K8=a8000000-0000-4000-8000-000000000008
claude_chat "$K8" 3 "$PROJ" $'user:hi\x1fPATH\x1fx' 'assistant:ok'
out=$("$LETHE" list --claude 2>&1)
check "the field separator in a Claude prompt stays in the title" '[[ $out == *"hi PATH x"* && $out != *"invalid number"* && $out != *"non valable"* ]]' "$out"
K9=a9000000-0000-4000-8000-000000000009
claude_chat "$K9" 3 "$PROJ" $'user:safe \e]0;RESTORED\a title' 'assistant:ok'
"$LETHE" delete -y "$K9" >/dev/null 2>&1
out=$("$LETHE" trash restore "$K9")
check "restoring prints no control characters" '[[ $out != *$'"'"'\e'"'"'* && $out == *"RESTORED"* ]]' "$(printf '%q' "$out")"
Ka=aa000000-0000-4000-8000-00000000000a
claude_chat "$Ka" 3 "$PROJ" $'user:x\xc2\x9b2Jy' 'assistant:ok'
out=$(LC_ALL=C "$LETHE" list --claude)
check "C1 controls are removed outside a UTF-8 locale too" '[[ $out != *$'"'"'\xc2\x9b'"'"'* && $out == *x2Jy* ]]' "$(printf '%q' "$out")"

echo "audit: data conservation"
reset_fixture
"$LETHE" delete -y "$G" >/dev/null 2>&1
entry=$(echo "$TRASH"/*)
rm -f "$entry/files/projects/${CPROJ##*/}/$G.jsonl"
out=$("$LETHE" trash restore "$G" 2>&1) && status=0 || status=$?
check "a restore without its transcript fails, and keeps the entry" '((status == 1)) && [[ -d $entry && $out == *"transcript is missing"* && $out != *restored:* ]]' "$out"
reset_fixture
printf '{"display":"keep this prompt","sessionId":"%s"}\n' "$G" >"$CLAUDE_CONFIG_DIR/history.jsonl"
"$LETHE" delete -y "$G" >/dev/null 2>&1
if ((EUID != 0)); then
    chmod 444 "$CLAUDE_CONFIG_DIR/history.jsonl"
    out=$("$LETHE" trash restore "$G" 2>&1) && status=0 || status=$?
    chmod 644 "$CLAUDE_CONFIG_DIR/history.jsonl"
    check "a history that cannot be written fails the restore, whole" \
        '((status == 1)) && [[ ! -e $CPROJ/$G.jsonl && $out == *"still in the trash"* ]] && [[ -f $(echo "$TRASH"/*/history.jsonl) ]]' "$out"
    "$LETHE" trash restore "$G" >/dev/null 2>&1
    check "... and it can be restored afterwards, prompts included" '[[ -f $CPROJ/$G.jsonl ]] && grep -q "keep this prompt" "$CLAUDE_CONFIG_DIR/history.jsonl"'
fi
reset_fixture
mkdir -p "$WORK/failmv"
printf '#!/bin/sh\nn=$(cat "%s/mv-count" 2>/dev/null || echo 0); n=$((n + 1)); echo $n >"%s/mv-count"\n[ "$n" -lt 2 ] || exit 1\nexec /bin/mv "$@"\n' "$WORK" "$WORK" >"$WORK/failmv/mv"
chmod +x "$WORK/failmv/mv"
rm -f "$WORK/mv-count"
out=$(PATH=$WORK/failmv:$PATH "$LETHE" delete -y "$G" 2>&1) || true
check "a rollback that fails keeps what it could not put back" \
    '[[ -f $CPROJ/$G.jsonl && -n $(find "$TRASH" -path "*/files/*" 2>/dev/null) && $out == *"could not be put back"* ]]' "$out"
reset_fixture
printf '{"display":"forget me","sessionId":"%s"}\n{"display":"stays","sessionId":"x"}\n' "$G" >"$WORK/real-history"
ln -s "$WORK/real-history" "$CLAUDE_CONFIG_DIR/history.jsonl"
"$LETHE" delete -y "$G" >/dev/null 2>&1
check "a symlinked history stays a link, and its target is cleaned" \
    '[[ -L $CLAUDE_CONFIG_DIR/history.jsonl ]] && ! grep -q "forget me" "$WORK/real-history" && grep -q stays "$WORK/real-history"'
rm -f "$WORK/real-history"
reset_fixture
K2b=a2b00000-0000-4000-8000-00000000000b
claude_chat "$K2b" 3 "$PROJ" 'user:second trashed' 'assistant:ok'
"$LETHE" delete -y "$G" "$K2b" >/dev/null 2>&1
printf '{bad' >"$(echo "$TRASH"/claude-"$G".*/manifest.json)"
out=$("$LETHE" trash 2>/dev/null) && status=0 || status=$?
check "one unreadable manifest does not hide the trash" '((status == 0)) && [[ $out == *"second trashed"* && $out == *"unreadable manifest"* ]]' "$out"
out=$("$LETHE" trash empty -n 2>/dev/null) && status=0 || status=$?
check "... nor block emptying it" '((status == 0)) && [[ $out == *"Would permanently delete 2"* ]]' "$out"
"$LETHE" trash restore "$K2b" >/dev/null 2>&1
check "... nor restoring the rest" '[[ -f $CPROJ/$K2b.jsonl ]]'
reset_fixture
sqlite3 "$DB" "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 3400)
    INSERT INTO threads (id, rollout_path, created_at, updated_at, source, model_provider, cwd, title, archived, preview, recency_at)
    SELECT printf('b%07x-0000-4000-8000-%012x', i, i), '/gone/' || i, 1000, 1000, 'cli', 'openai', '/gone', 't', 0, '', 1000 FROM n;"
out=$("$LETHE" delete -n --codex --dir /gone 2>&1)
check "a selection of thousands of Codex sessions is planned" '[[ $out == *"Delete 3400 session(s)"* ]]' "${out:0:300}"
out=$(cd / && "$LETHE" delete -n --codex --dir ./gone 2>&1)
check "a relative --dir finds the sessions of a project that is gone" '[[ $out == *"Delete 3400 session(s)"* ]]' "${out:0:300}"

echo "audit: commands"
reset_fixture
expect_status "trash --help" 0 trash --help
expect_status "trash list --help" 0 trash list --help
expect_status "trash restore --help" 0 trash restore --help
expect_status "completion --help" 0 completion --help
expect_ids "durations: mo means months, like the AGE column" "$("$LETHE" list --ids --older-than 2m | tr '\n' ' ')" --older-than 2mo
out=$("$LETHE" stats --dir "$WORK/other")
check "stats suggestions keep the filters" '[[ $out == *"delete --empty --dir $WORK/other"* ]]' "$out"
out=$("$LETHE" stats --codex)
check "... the agent too" '[[ $out == *"delete --empty --codex"* ]]' "$out"
out=$("$LETHE" stats --idle)
check "... and the status" '[[ $out == *"delete --empty --idle"* ]]' "$out"
out=$("$LETHE" delete --claude -y 2>&1) || true
check "an agent alone is refused, and the message says so" '[[ $out == *"an agent alone is not enough"* ]]' "$out"
out=$(bash -c 'source <("$1" completion bash); COMP_WORDS=(lethe stats --s); COMP_CWORD=2; _lethe; echo "${COMPREPLY[*]}"; COMP_WORDS=(lethe list --so); _lethe; echo "${COMPREPLY[*]}"' _ "$LETHE")
check "completion offers --sort only where it works" '[[ $out == $'"'"'\n--sort'"'"' ]]' "$out"
out=$("$LETHE" list --claude)
check "list shows the ids commands take" '[[ $(head -n 1 <<<"$out") == *" ID "* && $out == *"${G:0:8}"* ]]' "$out"
out=$("$LETHE" list --codex)
check "... with the length that makes them unique" '[[ $out == *"${A:0:8}"* ]]' "$out"
codex_session "$V1" 3 0 cli openai "$PROJ" "First twin" "one"
codex_session "$V2" 3 0 cli openai "$PROJ" "Second twin" "the other twin"
out=$("$LETHE" list --codex)
check "... ids sharing 8 characters get a longer column" '[[ $out == *"01a02791-0000"* && $out == *"01a02791-1111"* ]]' "$out"
out=$("$LETHE" list --codex --grep "other twin")
check "... even when a filter hides the other one" '[[ $out == *"01a02791-1111"* && $out != *"01a02791-0000"* ]]' "$out"
expect_status "an ambiguous id prefix is refused" 1 delete -y 01a02791
check "... and deletes nothing" 'codex_exists "$V1" && codex_exists "$V2"'
out=$(COLUMNS=80 "$LETHE" delete -n "$D" "$A" | perl -CSD -ne 'print if length > 81')
check "the plan fits 80 columns" '[[ -z $out ]]' "$out"
# Byte-counted in the C locale (bare containers): see "columns count wide characters twice".
if [[ $(locale charmap 2>/dev/null) == UTF-8 ]]; then
    out=$(bash -c 'source <(sed "s/^main \"\$@\"\$//" "$1"); fit_mid a "~/clients/acme/workspace/monorepo/packages/shared-component" 40; fit_mid b "~/short" 12; printf "[%s][%s]" "$a" "$b"' _ "$LETHE")
    check "long projects keep both ends in the menu" '[[ $out == "[~/clients/acme/work…ges/shared-component"* && $out == *"][~/short     ]" ]]' "$out"
fi

echo "audit: narrow terminals and labels"
reset_fixture
"$LETHE" delete -y "$H" >/dev/null 2>&1
mkdir -p "$WORK/nt"
for f in agent status filter; do printf 'all\n' >"$WORK/nt/$f"; done
printf 'recent\n' >"$WORK/nt/sort"; : >"$WORK/nt/grep"; : >"$WORK/nt/dir"; printf 'short\n' >"$WORK/nt/keys"
printf 'active\n' >"$WORK/nt/branches"; printf 'conversation\n' >"$WORK/nt/panel"; printf 'hidden\n' >"$WORK/nt/subagents"
LETHE_STATE=$WORK/nt "$LETHE" __rows >/dev/null
out=$(<"$WORK/nt/label")
check "the picker label counts sessions and subagents apart" '[[ $out == *"7 session(s) + 1 subagent(s)"* ]]' "$out"
out=$(FZF_COLUMNS=50 LETHE_STATE=$WORK/nt "$LETHE" __state footer)
check "at 50 columns the footer keeps Esc and F1" '[[ $(wc -l <<<"$out") -eq 2 && $out == *"Esc quit"* && $out == *"F1 all keys"* ]]' "$out"
# fzf puts the footer under the list only (55% of the width once the preview
# makes 50 columns on the right) and cuts what goes past it, less 6 columns.
long=""
for cols in 60 80 111 112 120 150 200; do
    list=$cols
    ((cols * 45 / 100 < 50)) || list=$((cols - cols * 45 / 100))
    for view in all trash; do
        printf '%s\n' "$view" >"$WORK/nt/filter"
        for keys in short full; do
            printf '%s\n' "$keys" >"$WORK/nt/keys"
            out=$(FZF_COLUMNS=$cols LETHE_STATE=$WORK/nt "$LETHE" __state footer)
            last=F1\ all\ keys
            [[ $keys == short ]] || last=""
            if perl -CSD -lne "exit 1 if length > $list - 6" <<<"$out" && [[ $out == *"$last" ]]; then :; else
                long+="$cols $view $keys:"$'\n'"$out"$'\n'
            fi
        done
    done
done
printf 'all\n' >"$WORK/nt/filter" && printf 'short\n' >"$WORK/nt/keys"
check "the footer lines fit under the list, F1 last in the short view" '[[ -z $long ]]' "$long"
out=$(FZF_COLUMNS=50 LETHE_STATE=$WORK/nt REINDEX=0 bash -c 'source <(sed "s/^main \"\$@\"\$//" "$1"); choose_lines filter' _ "$LETHE" | cut -f 2 | perl -CSD -pe 's/\e\[[0-9;]*m//g' | perl -CSD -ne 'print if length > 47')
check "at 50 columns the menus keep their counts" '[[ -z $out ]]' "$out"
out=$(FZF_COLUMNS=50 FZF_SELECT_COUNT=1 LETHE_STATE=$WORK/nt "$LETHE" __marked "$A")
check "at 50 columns the marked size stays" '[[ $out == " 1 marked · "* && $out != *"session(s)"* ]]' "$out"
if [[ $(locale charmap 2>/dev/null) == UTF-8 ]]; then
    out=$(FZF_COLUMNS=50 LETHE_STATE=$WORK/nt "$LETHE" __rows | sed -n 2p | cut -f 2 | perl -pe 's/\e\[[0-9;]*m//g')
    check "at 50 columns the project and the size give way to the title" '[[ $out =~ ^.\ [a-z]+\ +[0-9]+[a-z]+\ \ .{10}\ \ [^\ ] && ${#out} -lt 60 ]]' "$out"
fi
LETHE_STATE=$WORK/nt "$LETHE" __state keys
LETHE_STATE=$WORK/nt "$LETHE" __state keys short
check "the footer can be forced short for the preview" '[[ $(<"$WORK/nt/keys") == short ]]'
reset_fixture
K2c=a2c00000-0000-4000-8000-00000000000c
claude_chat "$K2c" 3 "$WORK/other" 'user:another place' 'assistant:ok'
"$LETHE" delete -y "$G" "$K2c" >/dev/null 2>&1
out=$("$LETHE" trash | grep -v "in the trash" | perl -CSD -ne 'print index($_, /Design/ ? "Design" : "another"), "\n"' | sort -u | wc -l)
check "the trash list is aligned" '[[ ${out//[[:space:]]/} == 1 ]]' "$("$LETHE" trash)"
K2d=a2d00000-0000-4000-8000-00000000000d
claude_chat "$K2d" 3 "$PROJ" 'user:Write integration tests for the orders service and its retries' 'assistant:ok'
"$LETHE" delete -y "$K2d" >/dev/null 2>&1
out=$(COLUMNS=80 "$LETHE" trash)
long=$(perl -CSD -ne 'print if length > 80 && !/in the trash/' <<<"$out")
check "at 80 columns long trash titles are cut, not wrapped" \
    '[[ $out == *"Write integration tests f"*"…"* && -z $long ]]' "$out"
out=$("$LETHE" trash)
check "... and piped they stay whole" '[[ $out == *"Write integration tests for the orders service and its retries"* ]]' "$out"

echo "audit: previews of huge transcripts"
reset_fixture
Kb=ab000000-0000-4000-8000-00000000000b
claude_chat "$Kb" 3 "$PROJ" 'user:start of the session' 'assistant:ok'
head -c 34000000 /dev/zero | tr '\0' x >>"$CPROJ/$Kb.jsonl"
printf '\n' >>"$CPROJ/$Kb.jsonl"
jq -cn --arg k "$Kb" '{type: "user", uuid: "\($k)-end", parentUuid: "unknown-parent", cwd: "/x", timestamp: "2026-01-01T10:00:00.000Z", message: {role: "user", content: "end of the session"}}' >>"$CPROJ/$Kb.jsonl"
set_mtime "$(($(date +%s) - 3 * 86400))" "$CPROJ/$Kb.jsonl"
out=$(FZF_PREVIEW_COLUMNS=80 "$LETHE" show --preview "$Kb")
check "a huge transcript's preview shows its start and end, and says so" \
    '[[ $out == *"start of the session"* && $out == *"end of the session"* && $out == *"Very long transcript"* ]]' "${out:0:400}"
out=$("$LETHE" export "$Kb")
check "... export is not sampled" '[[ $out == *"end of the session"* && $out != *"Very long transcript"* ]]' "${out:0:300}"

echo "audit: gaps in coverage"
reset_fixture
printf '#!/bin/sh\npwd >"%s/claude.pwd"\necho "$*" >>"%s/claude.log"\n' "$WORK" "$WORK" >"$WORK/bin/claude"
(cd / && "$LETHE" resume "$G") >/dev/null 2>&1
check "resume starts in the session's directory" '[[ $(<"$WORK/claude.pwd") == "$PROJ" ]]' "$(cat "$WORK/claude.pwd")"
check "a Claude resume is not a fork" '[[ $(cat "$WORK/claude.log") == "--resume $G" ]]' "$(cat "$WORK/claude.log")"
"$LETHE" resume "$A" >/dev/null 2>&1
check "a Codex resume is not a fork" 'grep -qx "resume $A" "$WORK/codex.log"' "$(cat "$WORK/codex.log")"
reset_fixture
mkdir -p "$CLAUDE_CONFIG_DIR/debug" "$CLAUDE_CONFIG_DIR/todos"
echo d >"$CLAUDE_CONFIG_DIR/debug/$G.txt"; echo t >"$CLAUDE_CONFIG_DIR/todos/$G-1.json"
"$LETHE" delete -y "$G" >/dev/null 2>&1
check "debug and todo files go with their session" '[[ ! -e $CLAUDE_CONFIG_DIR/debug/$G.txt && ! -e $CLAUDE_CONFIG_DIR/todos/$G-1.json ]]'
"$LETHE" delete -y "$A" >/dev/null 2>&1
"$LETHE" trash empty -n >/dev/null
check "trash empty --dry-run removes nothing" '[[ -n $(ls -A "$TRASH") ]]'
out=$("$LETHE" trash empty -n -y 2>&1)
check "trash empty: --dry-run wins over --yes" '[[ -n $(ls -A "$TRASH") && $out == "Would permanently delete"* ]]' "$out"
expect_status "trash empty without a terminal needs --yes" 1 trash empty
check "... and removes nothing" '[[ -n $(ls -A "$TRASH") ]]'
"$LETHE" trash empty -y --older-than 1d >/dev/null
check "trash empty --older-than keeps what was trashed just now" '[[ -n $(ls -A "$TRASH") ]]'
manifest=$(echo "$TRASH"/*/manifest.json)
jq '.trashed_at = 1000' "$manifest" >"$manifest.new" && mv "$manifest.new" "$manifest"
"$LETHE" trash empty -y --older-than 1d >/dev/null
check "... and removes what is old enough" '[[ -z $(ls -A "$TRASH") ]]'
reset_fixture
"$LETHE" delete -y "$G" >/dev/null 2>&1
cp -a "$(echo "$TRASH"/*)" "$TRASH/claude-$G.copy"
expect_status "several trashed copies of a session are ambiguous" 1 trash restore "$G"
rm -rf "$TRASH/claude-$G.copy"
for opt in -n -y --dry-run; do
    out=$("$LETHE" trash restore "$G" "$opt" 2>&1) && status=0 || status=$?
    check "trash restore ID $opt is refused before anything is restored" \
        '((status == 2)) && [[ ! -e $CPROJ/$G.jsonl && $out == *"option"*"$opt"*"is not valid"* && $out != *restored:* ]]' "$out"
done
out=$("$LETHE" trash restore "$G" 99999999 2>&1) && status=0 || status=$?
check "... and so is an unknown id after a good one" '((status == 1)) && [[ ! -e $CPROJ/$G.jsonl && $out != *restored:* ]]' "$out"
out=$("$LETHE" trash restore "${G:0:8}" "$G" 2>&1) && status=0 || status=$?
check "the same session given twice is restored once" '((status == 0)) && [[ -f $CPROJ/$G.jsonl && $(grep -c restored: <<<"$out") == 1 ]]' "$out"
"$LETHE" delete -y "$G" >/dev/null 2>&1
manifest=$(echo "$TRASH"/*/manifest.json)
jq '.root = "relative" | .items = ["relative/x"]' "$manifest" >"$manifest.new" && mv "$manifest.new" "$manifest"
mkdir -p "$(echo "$TRASH"/*)/files" && echo x >"$(echo "$TRASH"/*)/files/x"
expect_status "a relative manifest root is refused" 1 trash restore "$G"
check "... and writes nothing" '[[ ! -e relative && ! -e $CPROJ/$G.jsonl ]]'
reset_fixture
check "--sort oldest ends with the most recent" '[[ $("$LETHE" list --ids --sort oldest --codex | tail -n 1) == "$E" ]]' "$("$LETHE" list --ids --sort oldest --codex)"
cp "$DB" "$CODEX_HOME/state_6.sqlite"
sqlite3 "$CODEX_HOME/state_6.sqlite" "UPDATE threads SET title = 'From the newest index' WHERE id = '$A';"
check "the newest Codex database is the one read" '[[ $("$LETHE" list --codex) == *"From the newest index"* ]]'
rm -f "$CODEX_HOME/state_6.sqlite"
sqlite3 "$DB" "UPDATE threads SET tokens_used = 5 WHERE id = '$E';"
expect_ids "a Codex session that used tokens is not empty" "$H" --empty
printf '{"type":"custom-title","customTitle":"My own title","sessionId":"%s"}\n' "$G" >>"$CPROJ/$G.jsonl"
set_mtime "$(($(date +%s) - 60 * 86400))" "$CPROJ/$G.jsonl"
check "a custom title wins over the automatic one" '[[ $("$LETHE" list --claude) == *"My own title"* ]]'
expect_ids "m means months in durations" "$A $C" --older-than 3m
reset_fixture
ts=$(($(date +%s) - 3600))
set_mtime "$ts" "$(codex_file "$B" 0)"
sqlite3 "$DB" "UPDATE threads SET updated_at = $ts, recency_at = $ts WHERE id = '$B';"
out=$("$LETHE" list --ids --older-than 12h)
check "h means hours: an hour-old session is not older than 12h" '[[ $out != *"$B"* && $out == *"$A"* ]]' "$out"
out=$("$LETHE" list --ids --newer-than 12h)
check "... and is newer than 12h" '[[ $out == *"$B"* && $out != *"$A"* ]]' "$out"
reset_fixture
mkdir -p "$CLAUDE_CONFIG_DIR/jobs/j1"
printf '{"state":"running","sessionId":"%s"}\n' "$G" >"$CLAUDE_CONFIG_DIR/jobs/j1/state.json"
out=$("$LETHE" delete -n "$G")
check "a running background job protects its session" '[[ $out == *"open in a running agent"* ]]' "$out"
printf '{"state":"done","sessionId":"%s"}\n' "$G" >"$CLAUDE_CONFIG_DIR/jobs/j1/state.json"
out=$("$LETHE" delete -n "$G")
check "... a finished one does not" '[[ $out != *"open in a running agent"* ]]' "$out"
if [[ -r /proc/$$/stat ]]; then
    printf '{"pid":%d,"sessionId":"%s","procStart":"1"}\n' "$$" "$H" >"$CLAUDE_CONFIG_DIR/sessions/recycled.json"
    expect_ids "a recycled PID does not make a session open" "$I" --running
fi
reset_fixture
printf '#!/bin/sh\ncase "$1" in --help) echo "--footer=X --list-border --id-nth --gutter"; exit 0 ;; esac\ncat >"%s/fzf.in"\nprintf "%%s\\n" "$@" >"%s/fzf.args"\n' "$WORK" "$WORK" >"$WORK/bin/fzf" && chmod +x "$WORK/bin/fzf"
for size in "200 50" "80 24" "50 18"; do
    rm -f "$WORK/fzf.in" "$WORK/fzf.args"
    COLUMNS=${size% *} LINES=${size#* } "$LETHE" pick </dev/null >/dev/null 2>&1 || true
    check "lethe pick starts fzf with the rows, panel layout, at $size" 'grep -q "Refactor parser" "$WORK/fzf.in"' "$(cat "$WORK/fzf.in" 2>/dev/null)"
done
check "F1 redraws: fzf leaves old borders when the footer changes height" 'grep -q "^--bind=f1:.*+clear-screen$" "$WORK/fzf.args"' "$(cat "$WORK/fzf.args")"
check "a resized terminal refills the footer to the new width" 'grep -q "^--bind=resize:transform-footer(.*__state footer)+clear-screen$" "$WORK/fzf.args"' "$(cat "$WORK/fzf.args")"
check "the preview wraps per character when fzf knows no wrap-word" 'grep -q "^--preview-window=right,45%,wrap,border-rounded" "$WORK/fzf.args"' "$(cat "$WORK/fzf.args")"
printf '#!/bin/sh\ncase "$1" in --help) echo "--footer=X --list-border --id-nth --gutter [no]wrap[-word]"; exit 0 ;; esac\nprintf "%%s\\n" "$@" >"%s/fzf.args"\n' "$WORK" >"$WORK/bin/fzf"
COLUMNS=200 LINES=50 "$LETHE" pick </dev/null >/dev/null 2>&1 || true
check "... and between words when it does" 'grep -q "^--preview-window=right,45%,wrap-word,border-rounded,<50(down,55%,wrap-word," "$WORK/fzf.args"' "$(cat "$WORK/fzf.args")"
printf '#!/bin/sh\ncase "$1" in --help) echo "--footer=X --list-border --id-nth --gutter"; exit 0 ;; esac\ncat >"%s/fzf.in"\nprintf "%%s\\n" "$@" >"%s/fzf.args"\n' "$WORK" "$WORK" >"$WORK/bin/fzf"
# bound KEY ACTION: fzf runs ACTION on KEY.
bound() { grep -- "^--bind=$1:" "$WORK/fzf.args" | grep -qF -- " $2"; }
check "picker: Ctrl-D deletes the marked sessions" 'bound ctrl-d "__action delete --from {+f1})"' "$(cat "$WORK/fzf.args")"
check "picker: Ctrl-X archives or unarchives them" 'bound ctrl-x "__action toggle --from {+f1})"'
check "picker: Ctrl-R resumes, Ctrl-K forks" 'bound ctrl-r "__resume {1})" && bound ctrl-k "__resume {1} fork)"'
check "picker: Ctrl-E exports" 'bound ctrl-e "__export {1})"'
# (tput reads these two variables, where it exists)
if [[ $(LINES=24 tput lines 2>/dev/null) == 24 ]]; then
    COLUMNS=80 LINES=24 "$LETHE" pick </dev/null >/dev/null 2>&1 || true
    check "on a short terminal the preview and the full key list take turns" \
        'grep -q "f1:.*hide-preview" "$WORK/fzf.args" && grep -q "ctrl-p:toggle-preview+execute-silent(.*__state keys short)" "$WORK/fzf.args"' "$(cat "$WORK/fzf.args")"
fi
# fzf 0.63 to 0.71 know --footer and --list-border, not every option of the
# panel layout (--header-lines-border=inline is 0.72): they get the plain one.
for v in 0.60.3 0.63.0 0.71.0 0.72.0; do
    printf '#!/bin/sh\ncase "$1" in --version) echo "%s (release)"; exit 0 ;; --help) echo "--footer=X --list-border --id-nth --gutter"; exit 0 ;; esac\ncat >"%s/fzf.in"\nprintf "%%s\\n" "$@" >"%s/fzf.args"\n' "$v" "$WORK" "$WORK" >"$WORK/bin/fzf"
    rm -f "$WORK/fzf.in" "$WORK/fzf.args"
    COLUMNS=80 LINES=24 "$LETHE" pick </dev/null >/dev/null 2>&1 || true
    if [[ $v == 0.72.0 ]]; then
        check "fzf $v gets the panel layout" 'grep -q "^--footer=" "$WORK/fzf.args" && grep -q "Refactor parser" "$WORK/fzf.in"' "$(cat "$WORK/fzf.args" 2>/dev/null)"
        # fzf's current-line bar (bg+) stays dark on a light terminal: its text
        # keeps fzf's own fg+, and the labels follow the terminal's text color.
        check "the panel layout's current line and labels stay readable on a light background" \
            'grep -q "^--color=.*fg+:bold" "$WORK/fzf.args" && ! grep "^--color=" "$WORK/fzf.args" | grep -q -e "fg+:-1" -e "label:7"' \
            "$(grep "^--color=" "$WORK/fzf.args" 2>/dev/null)"
        # The terminal's base cyan, yellow and green (6, 3, 2) are about 2:1 on
        # a light background: the accents use fixed 256-color shades.
        # shellcheck disable=SC2034 # read in the check below
        base='(^|[=,])(label|input-label|prompt|marker|hl\+?|spinner):[0-7](:|,|$)'
        check "the picker's accents stay readable on a light background" \
            '! grep "^--color=" "$WORK/fzf.args" | grep -qE "$base"' "$(grep "^--color=" "$WORK/fzf.args" 2>/dev/null)"
        mkdir -p "$WORK/cst" && echo all >"$WORK/cst/filter"
        LETHE_STATE=$WORK/cst "$LETHE" __choose dir </dev/null >/dev/null 2>&1 || true
        check "... and the Ctrl-F and Ctrl-W menus' too" \
            'grep -q "^--color=.*prompt:" "$WORK/fzf.args" && ! grep "^--color=" "$WORK/fzf.args" | grep -qE "$base"' "$(grep "^--color=" "$WORK/fzf.args" 2>/dev/null)"
    else
        check "fzf $v gets the plain layout, with no footer action" \
            '! grep -q -e "--footer" -e "transform-footer" -e "--preview-wrap-sign" -e "--header-lines-border" "$WORK/fzf.args" && grep -q "^--header=" "$WORK/fzf.args" && grep -q "Refactor parser" "$WORK/fzf.in"' "$(cat "$WORK/fzf.args" 2>/dev/null)"
    fi
done
printf '#!/bin/sh\ncase "$1" in --version) echo "0.60.3 (release)"; exit 0 ;; esac\nprintf "%%s\\n" "$@" >"%s/fzf.args"\n' "$WORK" >"$WORK/bin/fzf"
"$LETHE" pick </dev/null >/dev/null 2>&1 || true
check "the plain layout follows the terminal's text color, readable on a light background" \
    'grep -qx -e "--color=prompt:-1:bold,header:-1,info:8,label:-1" "$WORK/fzf.args"' "$(cat "$WORK/fzf.args")"
NO_COLOR=1 "$LETHE" pick </dev/null >/dev/null 2>&1 || true
check "... and NO_COLOR still wins over it" '[[ $(grep -e "^--color" "$WORK/fzf.args" | tail -1) == --color=bw ]]' "$(cat "$WORK/fzf.args")"
printf '#!/bin/sh\ncase "$1" in --version) echo "0.72.0 (release)"; exit 0 ;; --help) exit 0 ;; esac\necho "unknown option: --x" >&2\nexit 2\n' >"$WORK/bin/fzf"
out=$("$LETHE" pick </dev/null 2>&1) && rc=0 || rc=$?
check "the picker fails when fzf refuses its options" '[[ $rc == 2 && $out == *"unknown option"* ]]' "rc=$rc $out"
printf '#!/bin/sh\ncase "$1" in --version) echo "0.72.0 (release)"; exit 0 ;; --help) exit 0 ;; esac\nexit 130\n' >"$WORK/bin/fzf"
"$LETHE" pick </dev/null >/dev/null 2>&1 && rc=0 || rc=$?
check "... not when Esc closes it" '[[ $rc == 0 ]]' "rc=$rc"
rm -f "$WORK/bin/fzf"
# No fzf: plain `lethe` on a terminal shows the list and says why; piped, it stays quiet.
if command -v python3 >/dev/null 2>&1; then
    nofzf=""
    IFS=: read -ra dirs <<<"$PATH"
    for dir in "${dirs[@]}"; do
        if [[ -x $dir/fzf ]]; then
            mkdir -p "$WORK/nofzf$dir"
            for tool in "$dir"/*; do
                [[ ${tool##*/} == fzf* ]] || ln -sf "$tool" "$WORK/nofzf$dir/"
            done
            dir=$WORK/nofzf$dir
        fi
        nofzf+=${nofzf:+:}$dir
    done
    out=$(PATH=$nofzf python3 -c '
import os, pty, sys
pid, fd = pty.fork()
if pid == 0:
    os.execv(sys.argv[1], sys.argv[1:])
buf = b""
while True:
    try:
        data = os.read(fd, 4096)
    except OSError:
        break
    if not data:
        break
    buf += data
os.waitpid(pid, 0)
print(buf.decode(errors="replace"))
' "$LETHE" --codex 2>&1)
    check "without fzf, lethe on a terminal says the list stands in for the picker" \
        '[[ $out == *"fzf not found, so here is the list"* && $out == *"session(s)"* ]]' "$out"
    out=$(PATH=$nofzf "$LETHE" --codex 2>&1 </dev/null)
    check "... and piped, it shows the list alone" '[[ $out != *"fzf not found"* && $out == *"session(s)"* ]]' "$out"
fi
printf '%s\n' '{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"assistant says hello"}]}}' \
    '{"type":"realtime_item","payload":{"type":"transcript_segment","role":"user","text":"spoken words"}}' >>"$(codex_file "$B" 0)"
set_mtime "$(($(date +%s) - 2 * 86400))" "$(codex_file "$B" 0)"
out=$("$LETHE" export "$B")
check "Codex: assistant messages and voice segments are exported" '[[ $out == *"assistant says hello"* && $out == *"spoken words"* ]]' "$out"
total=$("$LETHE" list --json | jq '[.[].size // 0] | add')
want=$(bash -c 'source <(sed "s/^main \"\$@\"\$//" "$1"); human_size out "$2"; printf "%s" "$out"' _ "$LETHE" "$total")
out=$("$LETHE" stats | grep Total)
check "stats: the total is the sum of the sizes" '[[ $out == *" $want"* ]]' "$out (expected $want)"
if [[ -d /mnt && $(uname -s) == Linux ]]; then
    sqlite3 "$DB" "UPDATE threads SET cwd = '/mnt/lethe-absent-volume/project' WHERE id = '$B';"
    expect_ids "a project on an unmounted volume is not an orphan" "" --orphans --dir /mnt/lethe-absent-volume
fi
reset_fixture
out=$(bash -c 'source <(sed "s/^main \"\$@\"\$//" "$1"); init; codex_sql "CREATE TABLE lethe_write (a);" 2>/dev/null || true; query "DELETE FROM cx.threads;" 2>/dev/null || true' _ "$LETHE")
check "the Codex database cannot be written through lethe" \
    '[[ -z $(sqlite3 "$DB" "SELECT name FROM sqlite_master WHERE name = '"'"'lethe_write'"'"';") ]] && codex_exists "$A"' "$out"
if command -v zstd >/dev/null 2>&1; then
    reset_fixture
    plain=$(codex_file "$A" 0)
    mkdir -p "$WORK/zst"
    printf '%s\n' '{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"the compressed copy"}]}}' >"$WORK/zst/in"
    zstd -q -f "$WORK/zst/in" -o "$plain.zst"
    sqlite3 "$DB" "UPDATE threads SET rollout_path = '/gone/rollout-$A.jsonl' WHERE id = '$A';"
    out=$("$LETHE" export "$A")
    check "a plain transcript wins over its compressed copy" '[[ $out == *"please refactor the Parser"* && $out != *"compressed copy"* ]]' "$out"
fi

echo "search, one pass"
reset_fixture
L1=b1000000-0000-4000-8000-000000000001 L2=b2000000-0000-4000-8000-000000000002 L3=b3000000-0000-4000-8000-000000000003
claude_chat "$L1" 3 "$PROJ" 'user:literal a.b (c)+ here' 'assistant:ok'
claude_chat "$L2" 3 "$PROJ" 'user:literal axb cc here' 'assistant:ok'
expect_ids "--grep is literal: a dot is a dot" "$L1" --grep 'a.b (c)+'
jq -cn '{type: "user", uuid: "side", isSidechain: true, cwd: "/x", timestamp: "2026-01-01T10:00:00.000Z", message: {role: "user", content: "sidechainword"}}' >>"$CPROJ/$L2.jsonl"
jq -cn '{type: "assistant", uuid: "th", cwd: "/x", timestamp: "2026-01-01T10:00:00.000Z", message: {role: "assistant", content: [{type: "thinking", thinking: "thinkingword"}]}}' >>"$CPROJ/$L2.jsonl"
jq -cn '{type: "user", uuid: "me", isMeta: true, cwd: "/x", timestamp: "2026-01-01T10:00:00.000Z", message: {role: "user", content: "metaword"}}' >>"$CPROJ/$L2.jsonl"
set_mtime "$(($(date +%s) - 3 * 86400))" "$CPROJ/$L2.jsonl"
expect_ids "... a sidechain line of the main transcript is not searched" "" --grep sidechainword
expect_ids "... nor reasoning" "" --grep thinkingword
expect_ids "... nor meta messages" "" --grep metaword
if [[ $(locale charmap 2>/dev/null) == UTF-8 ]]; then
    claude_chat "$L3" 3 "$PROJ" 'user:Un ÉTÉ chaud' 'assistant:ok'
    expect_ids "... accents match in any case" "$L3" --grep 'été chaud'
fi
claude_session "$L3" 3 "$PROJ" "" "zzqxplain word"
expect_ids "... several matches in several sessions" "$A $G" --grep PARSER
sqlite3 "$DB" "UPDATE threads SET title = 'x' WHERE id = '$D';"
printf '%s\n' '{"type":"event_msg","payload":{"type":"user_message","message":"only in an event"}}' >"$(codex_file "$D" 1)"
set_mtime "$(($(date +%s) - 40 * 86400))" "$(codex_file "$D" 1)"
expect_ids "... a Codex transcript with only events is searched" "$D" --grep "only in an event"
printf '%s\n' '{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"clear text"}]}}' \
    '{"type":"event_msg","payload":{"type":"agent_message","message":"zzqx echo event"}}' >"$(codex_file "$D" 1)"
set_mtime "$(($(date +%s) - 40 * 86400))" "$(codex_file "$D" 1)"
expect_ids "... events do not count next to messages in clear, as in the conversation" "" --grep "zzqx echo event"

echo "the conversation, as it comes"
reset_fixture
L4=b4000000-0000-4000-8000-000000000004
claude_chat "$L4" 3 "$PROJ" 'user:<command-name>/x</command-name>'
out=$("$LETHE" show "$L4" | tail -n 1)
check "show says when there is no message" '[[ $out == "(no messages)" ]]' "$out"
out=$("$LETHE" show "$A" | tail -c 60)
check "show ends with one newline" '[[ $("$LETHE" show "$A" | tail -n 1) == *Parser* ]]' "$out"
out=$("$LETHE" show "$A" | awk 'prev == "" && $0 == "" { bad = 1 } { prev = $0 } END { exit bad }' && echo fine)
check "show has no doubled blank lines" '[[ $out == fine ]]' "$out"

echo "huge transcripts and Ctrl-G"
reset_fixture
L5=b5000000-0000-4000-8000-000000000005
claude_chat "$L5" 3 "$PROJ" 'user:start of it' 'assistant:ok'
head -c 18000000 /dev/zero | tr '\0' x >>"$CPROJ/$L5.jsonl"
printf '\n' >>"$CPROJ/$L5.jsonl"
jq -cn '{type: "user", uuid: "mid", parentUuid: "gone", cwd: "/x", timestamp: "2026-01-01T10:00:00.000Z", message: {role: "user", content: "needle in the middle"}}' >>"$CPROJ/$L5.jsonl"
head -c 18000000 /dev/zero | tr '\0' y >>"$CPROJ/$L5.jsonl"
printf '\n' >>"$CPROJ/$L5.jsonl"
set_mtime "$(($(date +%s) - 3 * 86400))" "$CPROJ/$L5.jsonl"
mkdir -p "$WORK/huge"
for f in agent status filter; do printf 'all\n' >"$WORK/huge/$f"; done
printf 'recent\n' >"$WORK/huge/sort"; : >"$WORK/huge/dir"; printf 'short\n' >"$WORK/huge/keys"
printf 'active\n' >"$WORK/huge/branches"; printf 'conversation\n' >"$WORK/huge/panel"; printf 'hidden\n' >"$WORK/huge/subagents"
"$LETHE" list >/dev/null
printf 'NEEDLE IN' >"$WORK/huge/grep"
out=$(LETHE_STATE=$WORK/huge FZF_PREVIEW_COLUMNS=80 "$LETHE" __preview "$L5")
check "Ctrl-G on a huge transcript finds the text anywhere, without reading the rest" \
    '[[ $out == *"1 messages mention “NEEDLE IN”"* && $out == *"needle in the middle"* && $(sed 1d <<<"$out") != *"start of it"* ]]' "${out:0:400}"
if command -v zstd >/dev/null 2>&1; then
    { printf '%s\n' '{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"start of the archive"}]}}'
      head -c 8000000 /dev/urandom | od -An -tx1 | tr -d ' \n'; printf '\n'
      printf '%s\n' '{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"end of the archive"}]}}'; } >"$WORK/huge/in"
    plain=$(codex_file "$A" 0)
    rm -f "$plain"
    zstd -q -f "$WORK/huge/in" -o "$plain.zst"
    out=$(FZF_PREVIEW_COLUMNS=80 "$LETHE" show --preview "$A")
    check "a huge compressed transcript is sampled too" '[[ $out == *"Very long transcript"* && $out == *"start of the archive"* ]]' "${out:0:400}"
fi

echo "stamps in one pass"
reset_fixture
out=$("$LETHE" delete -y "$G" "$B" 2>&1)
check "planned sessions are not seen as changed" '[[ $out != *"changed since"* && ! -e $CPROJ/$G.jsonl ]] && ! codex_exists "$B"' "$out"
reset_fixture
printf '%s' "$CPROJ/$G/subagents/agent-x.jsonl" >"$WORK/on-delete"
out=$("$LETHE" delete -y "$A" "$G" 2>&1) || true
check "a Claude session whose subagent wrote after the plan is left alone" '[[ $out == *"$G changed since the plan"* && -f $CPROJ/$G.jsonl ]]' "$out"

echo "project menu"
reset_fixture
LP1=$WORK/clients/acme/workspace/monorepo/packages/some-long-name/shared-component
LP2=$WORK/clients/beta/workspace/monorepo/packages/some-long-name/shared-component
mkdir -p "$LP1" "$LP2"
L6=b6000000-0000-4000-8000-000000000006 L7=b7000000-0000-4000-8000-000000000007
claude_chat "$L6" 3 "$LP1" 'user:one' 'assistant:ok'
claude_chat "$L7" 3 "$LP2" 'user:two' 'assistant:ok'
mkdir -p "$WORK/pm"
for f in agent status filter; do printf 'all\n' >"$WORK/pm/$f"; done
printf 'recent\n' >"$WORK/pm/sort"; : >"$WORK/pm/grep"; : >"$WORK/pm/dir"
"$LETHE" list >/dev/null
out=$(LETHE_STATE=$WORK/pm REINDEX=0 bash -c 'source <(sed "s/^main \"\$@\"\$//" "$1"); choose_lines dir' _ "$LETHE" | perl -pe 's/\e\[[0-9;]*m//g')
check "a shortened project keeps its whole path, searchable" '[[ $(grep "^$LP1" <<<"$out") == *"  $LP1" ]]' "$out"

echo "search at scale"
reset_fixture
# Many sessions and long paths: parallel greps share one pipe, lines must stay whole.
SCALE=$CLAUDE_CONFIG_DIR/projects/-a-rather-long-project-directory-name-so-that-output-lines-are-long-enough-to-fill-pipe-buffers
mkdir -p "$SCALE"
for n in $(seq 1 700); do
    id=$(printf 'c%07x-0000-4000-8000-000000000001' "$n")
    printf '{"type":"user","uuid":"u","cwd":"/x","timestamp":"2026-01-01T10:00:00.000Z","message":{"role":"user","content":"scaleword %d"}}\n' "$n" >"$SCALE/$id.jsonl"
done
find "$SCALE" -name '*.jsonl' -exec perl -e 'utime 1700000000, 1700000000, @ARGV' {} +
out=$("$LETHE" list --ids --grep scaleword --claude 2>&1 | wc -l)
check "--grep finds every session among hundreds" '[[ ${out//[[:space:]]/} == 700 ]]' "$out"

echo "age: the last message, protection: any write"
reset_fixture
Ag=d1000000-0000-4000-8000-000000000001
claude_chat "$Ag" 3 "$PROJ" 'user:old work' 'assistant:done'
printf '{"type":"cost-state","sessionId":"%s"}\n{"type":"mode","mode":"normal","sessionId":"%s"}\n' "$Ag" "$Ag" >>"$CPROJ/$Ag.jsonl"
out=$("$LETHE" list --claude | grep "old work")
check "metadata written today does not make a session young" '[[ $out == *" 3d "* ]]' "$out"
expect_ids "... --older-than still sees it old" "$Ag $G $H $I" --claude --older-than 1d
expect_ids "... but it counts as just written, and is protected" "$E $Ag" --recent
out=$("$LETHE" delete -n "$Ag")
check "... a deletion leaves it alone" '[[ $out == *"active in the last 10 minutes"* ]]' "$out"
out=$("$LETHE" delete -n --force "$Ag")
check "... --force lifts that" '[[ $out == *"Delete 1 session"* ]]' "$out"
out=$("$LETHE" show "$Ag" | sed -n 2p)
check "... show says so" '[[ $out == *recent* ]]' "$out"
printf '{"type":"cost-state","sessionId":"%s"}\n' "$Ag" >>"$CPROJ/$Ag.jsonl"
set_mtime "$(($(date +%s) - 3600))" "$CPROJ/$Ag.jsonl"
out=$("$LETHE" delete -n "$Ag")
check "... an hour later it can be deleted" '[[ $out == *"Delete 1 session"* ]]' "$out"

echo "0.7.6: running sessions, unread transcripts, hidden prompts"
TW=$WORK/v76
lv() { CLAUDE_CONFIG_DIR=$TW/claude CODEX_HOME=$TW/codex XDG_CACHE_HOME=$TW/cache XDG_DATA_HOME=$TW/data "$LETHE" "$@"; }
# tw_session ID TEXT — an old, closed session of throwaway home $TW, with a reply.
tw_session() {
    local f=$TW/claude/projects/-p/$1.jsonl stamp=2026-01-01T00:00:00.000Z
    mkdir -p "${f%/*}" "$TW/proj"
    jq -nc --arg c "$TW/proj" --arg t "$stamp" --arg p "$2" \
        '{type:"user",uuid:"u1",parentUuid:null,cwd:$c,timestamp:$t,entrypoint:"cli",message:{role:"user",content:$p}}' >"$f"
    [[ ${3:-} == noreply ]] || jq -nc --arg c "$TW/proj" --arg t "$stamp" \
        '{type:"assistant",uuid:"a1",parentUuid:"u1",cwd:$c,timestamp:$t,message:{role:"assistant",model:"claude-x",content:[{type:"text",text:"answer"}]}}' >>"$f"
    perl -e 'utime 1767225600, 1767225600, $ARGV[0]' "$f"
}
T1=71000000-0000-4000-8000-000000000001 T2=72000000-0000-4000-8000-000000000002
tw_session "$T1" "live one"
tw_session "$T2" "closed one"
mkdir -p "$TW/claude/sessions" "$TW/claude/jobs/a" "$TW/claude/jobs/b"
printf '{"pid":%d,"sessionId":"%s"}\n' "$$" "$T1" >"$TW/claude/sessions/$$.json"
printf '{"pid":999999999,"sess' >"$TW/claude/sessions/0bad.json" # sorted first
check "an invalid manifest does not hide a running session" '[[ $(lv list --running --ids) == "$T1" ]]'
out=$(lv delete -y "$T1" 2>&1)
check "... which cannot be deleted" '[[ -f $TW/claude/projects/-p/$T1.jsonl && $out == *"open in a running agent"* ]]' "$out"
rm -f "$TW/claude/sessions/0bad.json"
# A PID no process has: sessions/2.json would be the suite's own manifest when it runs as PID 2.
printf '[1]' >"$TW/claude/sessions/999999998.json"
check "... nor by a manifest that is valid JSON of another shape" '[[ $(lv list --running --ids) == "$T1" ]]'
rm -f "$TW/claude/sessions/999999998.json" "$TW/claude/sessions/$$.json"
# The live process's own manifest, cut short.
printf '{"pid":%d,"sessionId":"%s","pro' "$$" "$T1" >"$TW/claude/sessions/$$.json"
check "a cut manifest of a live process still protects what it names" '[[ $(lv list --running --ids) == "$T1" ]]'
: >"$TW/claude/sessions/$$.json"
out=$(lv delete -y "$T2" 2>&1) && rc=0 || rc=$?
check "a live process with an unreadable manifest: nothing changes, and it says why" \
    '[[ $rc == 1 && -f $TW/claude/projects/-p/$T2.jsonl && $out == *"cannot read"*"nothing changed"* ]]' "$out"
rm -f "$TW/claude/sessions/$$.json"
printf '{"pid":999999999,"sess' >"$TW/claude/sessions/999999999.json"
out=$(lv delete -n "$T2" 2>&1)
check "a bad manifest of a dead process changes nothing" '[[ $out == *"Delete 1 session"* ]]' "$out"
rm -f "$TW/claude/sessions/999999999.json"
printf '{bad' >"$TW/claude/jobs/a/state.json"
printf '{"state":"running","sessionId":"%s"}\n' "$T1" >"$TW/claude/jobs/b/state.json"
check "an invalid job file does not hide a running job" '[[ $(lv list --running --ids) == "$T1" ]]'
out=$(lv delete -y "$T2" 2>&1) && rc=0 || rc=$?
check "... and if it names no session, nothing changes" '[[ $rc == 1 && $out == *"jobs/a/state.json"* ]]' "$out"
rm -rf "$TW/claude/jobs"

if [[ $(id -u) != 0 ]]; then
    T9=79000000-0000-4000-8000-000000000009
    tw_session "$T9" "never read yet"
    chmod 000 "$TW/claude/projects/-p/$T9.jsonl"
    check "an unreadable transcript is not empty" '[[ -z $(lv list --empty --ids 2>/dev/null) ]]'
    out=$(lv list 2>/dev/null)
    check "... and says so" '[[ $out == *"(unreadable transcript)"* ]]' "$out"
    chmod 644 "$TW/claude/projects/-p/$T9.jsonl"
    out=$(lv list 2>/dev/null)
    check "... and is read once it can be" '[[ $out == *"never read yet"* && $out != *"(unreadable"* ]]' "$out"
    rm -f "$TW/claude/projects/-p/$T9.jsonl"
fi

T3=73000000-0000-4000-8000-000000000003 T4=74000000-0000-4000-8000-000000000004
tw_session "$T3" "<my-button>UNIQUEKEBAB</my-button>"
tw_session "$T4" "<app-root>ONLYPROMPT</app-root>" noreply
check "a prompt in a hyphenated tag is found" '[[ $(lv list --ids --grep UNIQUEKEBAB) == "$T3" ]]'
out=$(lv export "$T3")
check "... and exported" '[[ $out == *"UNIQUEKEBAB"* ]]' "$out"
check "... and its session is not empty" '[[ -z $(lv list --empty --ids) ]]'
for tag in system-reminder command-name local-command-stdout environment_context task-notification; do
    T5=75000000-0000-4000-8000-000000000005
    tw_session "$T5" "<$tag>ZZINJECTED</$tag>"
    check "injected <$tag> stays hidden" '[[ -z $(lv list --ids --grep ZZINJECTED) ]]'
    rm -f "$TW/claude/projects/-p/$T5.jsonl"
done

T6=76000000-0000-4000-8000-000000000006 T7=77000000-0000-4000-8000-000000000007
tw_session "$T6" "$(printf '<command-message>review</command-message>\n<command-name>/review</command-name>\n<command-args>fix the UNIQUEARG parser</command-args>')"
tw_session "$T7" "$(printf '<command-name>/clear</command-name>\n<command-message>clear</command-message>\n<command-args></command-args>')" noreply
check "what is typed after a slash command is found" '[[ $(lv list --ids --grep UNIQUEARG) == "$T6" ]]'
out=$(lv show "$T6")
check "... and shown as the command" '[[ $out == *"/review fix the UNIQUEARG parser"* && $out != *"<command-args>"* ]]' "$out"
expect_t7=$(lv list --empty --ids)
check "a slash command with no text stays empty" '[[ $expect_t7 == "$T7" ]]' "$expect_t7"
check "... and its wrapper is not searched" '[[ -z $(lv list --ids --grep "command-message") ]]'

# Too old an fzf, and the installer.
printf '#!/bin/sh\ncase "$1" in --version) echo "0.38.0 (debian)"; exit 0 ;; esac\necho started >"%s/fzf.old"\n' "$WORK" >"$WORK/bin/fzf"
chmod +x "$WORK/bin/fzf"
out=$(lv pick 2>&1) && rc=0 || rc=$?
check "too old an fzf: the picker says what it needs" '[[ $rc == 1 && $out == *"0.45+"* && ! -e $WORK/fzf.old ]]' "$out"
printf '#!/bin/sh\nwhile [ $# -gt 1 ]; do if [ "$1" = -o ]; then o=$2; fi; shift; done; cp "%s" "$o"\n' "$LETHE" >"$WORK/bin/curl"
chmod +x "$WORK/bin/curl"
out=$(HOME=$TW/h SHELL=/bin/bash PATH=$WORK/bin:$PATH sh "$ROOT/install.sh" 2>&1)
check "too old an fzf: the installer says so" '[[ $out == *"fzf-0.45+"* && $out == *"0.38.0"* && $out != *"✓ fzf"* ]]' "$out"
rm -f "$WORK/bin/fzf"
if command -v dash >/dev/null 2>&1; then
    out=$(HOME=$TW/h2 dash -c 'unset SHELL; exec dash "$0"' "$ROOT/install.sh" 2>&1) && rc=0 || rc=$?
    check "the installer works without SHELL" '[[ $rc == 0 && $out == *"added to your PATH"* ]]' "$out"
fi
rm -f "$WORK/bin/curl"

# No sqlite3: the missing command is what is reported.
mkdir -p "$TW/nosql"
for tool in bash env dirname basename find sed awk grep cut jq sort date cat mktemp rm; do
    ln -s "$(command -v "$tool")" "$TW/nosql/$tool"
done
out=$(PATH=$TW/nosql lv list --older-than 1d 2>&1) || true
check "without sqlite3, a valid duration is not called invalid" '[[ $out == *"required command not found: sqlite3"* && $out != *"invalid duration"* ]]' "$out"

# The trash notice: only for what is really planned.
sqlite3 "$DB" "UPDATE threads SET updated_at = 1700000000, recency_at = 1700000000 WHERE id = '$A';" </dev/null
out=$("$LETHE" delete -n "$A")
check "no trash notice when only Codex sessions are deleted" '[[ $out == *"Delete"* && $out != *"go to the trash"* && $out == *"deleted for good"* ]]' "$out"

echo "0.7.7: orphans, many marks, read-only Codex, many subagents, locale"
TX=$WORK/v77
lx() { CLAUDE_CONFIG_DIR=$TX/claude CODEX_HOME=$TX/codex XDG_CACHE_HOME=$TX/cache XDG_DATA_HOME=$TX/data "$LETHE" "$@"; }
# tx_session ID PROMPT START_DIR [LAST_DIR]
tx_session() {
    local f=$TX/claude/projects/-p/$1.jsonl stamp=2026-01-01T00:00:00.000Z
    mkdir -p "${f%/*}"
    jq -nc --arg c "$3" --arg t "$stamp" --arg p "$2" \
        '{type:"user",uuid:"u1",parentUuid:null,cwd:$c,timestamp:$t,entrypoint:"cli",message:{role:"user",content:$p}}' >"$f"
    jq -nc --arg c "${4:-$3}" --arg t "$stamp" \
        '{type:"assistant",uuid:"a1",parentUuid:"u1",cwd:$c,timestamp:$t,message:{role:"assistant",model:"claude-x",content:[{type:"text",text:"answer"}]}}' >>"$f"
    perl -e 'utime 1767225600, 1767225600, $ARGV[0]' "$f"
}
X1=81000000-0000-4000-8000-000000000001 X2=82000000-0000-4000-8000-000000000002
mkdir -p "$TX/live/build" "$TX/dead/build"
tx_session "$X1" "went into a build directory" "$TX/live" "$TX/live/build"
tx_session "$X2" "project gone too" "$TX/dead" "$TX/dead/build"
expect_x=$(lx list --dir "$TX/live/build" --ids)
check "--dir is where the session is now" '[[ $expect_x == "$X1" ]]' "$expect_x"
rm -rf "$TX/live/build" "$TX/dead"
expect_x=$(lx list --orphans --ids)
check "a removed build directory does not make an orphan; a removed project does" '[[ $expect_x == "$X2" ]]' "$expect_x"
out=$(lx stats)
check "... stats counts the same" '[[ $out == *"1 session(s) whose project directory is gone"* ]]' "$out"
X3=83000000-0000-4000-8000-000000000003
mkdir -p "$TX/nas"
tx_session "$X3" "on a share that is not mounted" "$TX/nas/project"
expect_x=$(lx list --orphans --ids)
out=$(lx stats)
check "a project under an empty mount point (share not mounted) is not an orphan, in stats too" \
    '[[ $expect_x == "$X2" && $out == *"1 session(s) whose project directory is gone"* ]]' "$expect_x"$'\n'"$out"
rm -f "$TX/claude/projects/-p/$X3.jsonl"
printf '#!/bin/sh\necho "in $PWD: $*"\n' >"$WORK/bin/claude" && chmod +x "$WORK/bin/claude"
out=$(cd "$WORK" && lx resume "$X1" 2>&1)
check "resume falls back to where the session started" '[[ $out == *"in $TX/live: --resume $X1"* && $out == *"no longer exists"* ]]' "$out"
# sqlite3 before 3.50 prints control characters raw; 3.50+ does with -escape off.
real_sqlite=$(command -v sqlite3)
if "$real_sqlite" -escape off :memory: 'SELECT 1;' >/dev/null 2>&1; then
    printf '#!/bin/sh\nexec "%s" -escape off "$@"\n' "$real_sqlite" >"$WORK/bin/sqlite3" && chmod +x "$WORK/bin/sqlite3"
fi
X4=84000000-0000-4000-8000-000000000004 X5=85000000-0000-4000-8000-000000000005
x_origin=$TX/orig$'\e]0;ORIGIN\a' x_dead=$TX/gone$'\e]0;DEAD\a'
mkdir -p "$x_origin"
tx_session "$X4" "hostile directory names" "$x_origin" "$x_origin/sub"$'\e]52;c;cHduZWQ=\a'
tx_session "$X5" "hostile and gone" "$x_dead" "$x_dead/sub"$'\e]0;SUB\a'
out=$(cd "$WORK" && lx resume "$X4" 2>&1 >/dev/null; lx fork "$X4" 2>&1 >/dev/null; lx resume "$X5" 2>&1 >/dev/null)
# shellcheck disable=SC2034 # read in the check below
pwd_x=$(cd "$WORK" && lx resume "$X4" 2>/dev/null)
check "resume does not send the escape sequences of a gone directory to the terminal, and still starts there" \
    '[[ $out != *[$'"'"'\e\a'"'"']* && $(grep -c "no longer exists" <<<"$out") == 3 && $pwd_x == "in $x_origin: --resume $X4" ]]' "$(od -c <<<"$out")"
rm -f "$WORK/bin/claude" "$WORK/bin/sqlite3" "$TX/claude/projects/-p/$X4.jsonl" "$TX/claude/projects/-p/$X5.jsonl"

mkdir -p "$TX/st"
for f in agent status sort filter; do : >"$TX/st/$f"; done
printf 'all\n' | tee "$TX/st/agent" "$TX/st/status" "$TX/st/filter" >/dev/null
printf 'recent\n' >"$TX/st/sort"
: >"$TX/st/grep"; : >"$TX/st/dir"; : >"$TX/st/label"
printf '%s\t10\n' "$X2" >"$TX/st/sizes"
printf '%s\n' "$X2" >"$TX/marks"
out=$(FZF_SELECT_COUNT=1 LETHE_STATE=$TX/st lx __marked --from "$TX/marks")
check "the marked size reads the ids from a file" '[[ $out == " 1 marked · 10B"* ]]' "$out"
out=$(printf '\n' | lx __action delete --from "$TX/marks" 2>&1 || true)
check "the picker's actions read the ids from a file" '[[ $out == *"Delete 1 session"* ]]' "$out"
out=$(lx __action delete --from "$TX/nothing" 2>&1 </dev/null || true)
check "... a missing file changes nothing" '[[ -z $out ]]' "$out"

if command -v python3 >/dev/null 2>&1; then
    mkdir -p "$TX/wal/sessions"
    python3 - "$TX/wal/state_5.sqlite" <<'WAL' || true
import os, signal, sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("pragma journal_mode=wal")
c.execute("pragma wal_autocheckpoint=0")
c.execute("create table threads(id text primary key, rollout_path text, created_at int, updated_at int, source text, model_provider text, cwd text, title text, archived int default 0)")
for i in range(20):
    c.execute("insert into threads values(?,?,1700000000,1700000000,'cli','openai','/x','t',0)", (f"aaaaaaaa-0000-4000-8000-{i:012d}", f"/nope/{i}"))
c.commit()
os.kill(os.getpid(), signal.SIGKILL)
WAL
    if [[ -s $TX/wal/state_5.sqlite-wal ]]; then
        # shellcheck disable=SC2034 # read in the check below
        before=$(cksum <"$TX/wal/state_5.sqlite")
        n=$(CODEX_HOME=$TX/wal CLAUDE_CONFIG_DIR=$TX/none XDG_CACHE_HOME=$TX/cache XDG_DATA_HOME=$TX/data "$LETHE" list --ids | wc -l)
        check "a Codex database left in WAL mode is read, with what its WAL holds" '[[ ${n//[[:space:]]/} == 20 ]]' "$n"
        check "... and not written" '[[ $(cksum <"$TX/wal/state_5.sqlite") == "$before" && -s $TX/wal/state_5.sqlite-wal ]]'
    fi
fi
# A directory name SQLite's URIs would misread.
mkdir -p "$TX/o%41dd?#/sessions"
cp "$DB" "$TX/o%41dd?#/state_5.sqlite"
n=$(CODEX_HOME="$TX/o%41dd?#" CLAUDE_CONFIG_DIR=$TX/none XDG_CACHE_HOME=$TX/cache XDG_DATA_HOME=$TX/data "$LETHE" list --ids --subagents 2>&1 | wc -l)
check "a Codex home with %, ? and # in its name is read" '((n > 0))' "$n"

X3=83000000-0000-4000-8000-000000000003
tx_session "$X3" "very many subagents" "$TX/live"
mkdir -p "$TX/claude/projects/-p/$X3/subagents"
perl -e 'my ($d) = @ARGV; for my $n (1 .. 800) {
    open my $o, ">", "$d/agent-a$n.jsonl" or die; close $o;
    open my $m, ">", "$d/agent-a$n.meta.json" or die;
    printf $m q({"agentType":"g","description":"%0150d","toolUseId":"toolu_%024d"}), $n, $n; close $m; }' "$TX/claude/projects/-p/$X3/subagents"
out=$(lx show "$X3" 2>&1)
check "show works with very many subagents" '[[ $out == *"answer"* && $out != *"too long"* ]]' "${out:0:300}"
out=$(lx export "$X3" 2>&1)
check "... and export" '[[ $out == *"answer"* && $out != *"too long"* ]]' "${out:0:300}"
out=$(FZF_PREVIEW_COLUMNS=60 lx show --preview "$X3" 2>&1)
check "... and the preview" '[[ $out == *"answer"* ]]' "${out:0:300}"
# Indexing a session does not start processes per subagent: count the jq calls
# for 2 subagents, then for 60 (half of them without a meta file).
TJ=$WORK/jqcount
mkdir -p "$TJ/bin"
printf '#!/bin/sh\nprintf x >>"%s"\nexec %s "$@"\n' "$TJ/calls" "$(command -v jq)" >"$TJ/bin/jq"
chmod +x "$TJ/bin/jq"
X6=86000000-0000-4000-8000-000000000006
jq_calls() { # jq_calls N: jq processes started to index a session with N subagents
    rm -rf "$TJ/claude" "$TJ/cache"
    TX=$TJ tx_session "$X6" "many subagents" "$TJ"
    mkdir -p "$TJ/claude/projects/-p/$X6/subagents"
    perl -e 'my ($d, $f, $n) = @ARGV; open my $p, ">>", $f or die;
        for my $i (1 .. $n) {
            open my $o, ">", "$d/agent-a$i.jsonl" or die;
            print $o qq({"type":"user","uuid":"s$i","timestamp":"2026-01-01T00:00:01.000Z","isSidechain":true,"message":{"role":"user","content":"go"}}\n); close $o;
            if ($i % 2) { open my $m, ">", "$d/agent-a$i.meta.json" or die; print $m qq({"description":"task $i","toolUseId":"toolu_m$i"}); close $m; }
            else { print $p qq({"type":"user","uuid":"r$i","parentUuid":"a1","timestamp":"2026-01-01T00:00:02.000Z","toolUseResult":{"agentId":"a$i"},"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_p$i"}]}}\n); } }' \
        "$TJ/claude/projects/-p/$X6/subagents" "$TJ/claude/projects/-p/$X6.jsonl" "$1"
    : >"$TJ/calls"
    PATH=$TJ/bin:$PATH CLAUDE_CONFIG_DIR=$TJ/claude CODEX_HOME=$TJ/codex XDG_CACHE_HOME=$TJ/cache XDG_DATA_HOME=$TJ/data "$LETHE" list --ids >/dev/null
    wc -c <"$TJ/calls"
}
few=$(jq_calls 2)
many=$(jq_calls 60)
check "indexing 60 subagents starts no more jq than indexing 2" '((many - few < 5))' "2 subagents: $few, 60 subagents: $many"
out=$(sqlite3 "$TJ"/cache/lethe/claude-v9-*.sqlite "SELECT count(*), count(DISTINCT tooluse), min(started) > 0 FROM claude_sub
    WHERE tooluse = 'toolu_' || CASE WHEN CAST(substr(agent, 2) AS INTEGER) % 2 THEN 'm' ELSE 'p' END || substr(agent, 2);")
check "... each with its tool call, from its meta file or its session, and its start" '[[ $out == "60|60|1" ]]' "$out"
# Nor does reading it with its subagents (export, show, the previews).
jq_export_calls() { # jq_export_calls N: jq processes started to export a session with N subagents
    jq_calls "$1" >/dev/null
    : >"$TJ/calls"
    PATH=$TJ/bin:$PATH CLAUDE_CONFIG_DIR=$TJ/claude CODEX_HOME=$TJ/codex XDG_CACHE_HOME=$TJ/cache XDG_DATA_HOME=$TJ/data "$LETHE" export "$X6" --subagents >"$TJ/export"
    wc -c <"$TJ/calls"
}
few=$(jq_export_calls 2)
many=$(jq_export_calls 60)
check "exporting 60 subagents starts no more jq than exporting 2" '((many - few < 5))' "2 subagents: $few, 60 subagents: $many"
out=$(grep -c '^go$' "$TJ/export")
check "... and gives the task of each" '[[ $out == 60 ]]' "$out $(head -c 600 "$TJ/export")"

X4=84000000-0000-4000-8000-000000000004
tx_session "$X4" "été chaud" "$TX/live"
if LC_ALL=C.UTF-8 grep -qiF 'É' <<<'é' 2>/dev/null; then
    expect_x=$(LC_ALL=C lx list --ids --grep 'ÉTÉ')
    check "--grep ignores the case of accents in the C locale" '[[ $expect_x == "$X4" ]]' "$expect_x"
fi

# Codex sets threads.cwd to where a session was last resumed; where it started
# is only in the session_meta line of its rollout.
TC=$WORK/resumed
lc() { CLAUDE_CONFIG_DIR=$TC/none CODEX_HOME=$TC/codex XDG_CACHE_HOME=$TC/cache XDG_DATA_HOME=$TC/data "$LETHE" "$@"; }
X5=85000000-0000-4000-8000-000000000005
mkdir -p "$TC/codex/sessions" "$TC/start" "$TC/later"
sqlite3 "$TC/codex/state_5.sqlite" "$(sqlite3 "$DB" .schema)"
{
    printf '{"type":"session_meta","payload":{"id":"%s","cwd":"%s"}}\n' "$X5" "$TC/start"
    printf '{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"first prompt"}]}}\n'
} >"$TC/codex/sessions/rollout-$X5.jsonl"
sqlite3 "$TC/codex/state_5.sqlite" "INSERT INTO threads (id, rollout_path, created_at, updated_at, source, model_provider, cwd, title, recency_at)
    VALUES ('$X5', '$TC/codex/sessions/rollout-$X5.jsonl', 1700000000, 1700000000, 'exec', 'openai', '$TC/later', 'resumed elsewhere', 1700000000);"
set_mtime 1700000000 "$TC/codex/sessions/rollout-$X5.jsonl"
rm -rf "$TC/later"
expect_x=$(lc list --orphans --ids)
out=$(lc stats)
check "a Codex session resumed in a directory since removed is not an orphan while it started in a live one, in stats too" \
    '[[ -z $expect_x && $out != *"whose project directory is gone"* ]]' "$expect_x"$'\n'"$out"
printf '#!/bin/sh\necho "in $PWD: $*"\n' >"$WORK/bin/codex" && chmod +x "$WORK/bin/codex"
out=$(cd / && lc resume "$X5" 2>&1)
check "... resume starts it where it started" '[[ $out == *"in $TC/start: resume $X5"* && $out == *"no longer exists"* ]]' "$out"
cp "$WORK/codex.fake" "$WORK/bin/codex"
printf '#!/bin/sh\ncat >"%s/clipboard"\n' "$WORK" >"$WORK/bin/pbcopy" && chmod +x "$WORK/bin/pbcopy"
WAYLAND_DISPLAY="" DISPLAY="" lc __copy "$X5" </dev/null
check "... and Ctrl-Y copies a command that goes there" \
    '[[ $(<"$WORK/clipboard") == "cd $TC/start && codex resume $X5" ]]' "$(cat "$WORK/clipboard" 2>/dev/null)"
rm -rf "$TC/start"
expect_x=$(lc list --orphans --ids)
check "... it is an orphan once both are gone" '[[ $expect_x == "$X5" ]]' "$expect_x"

# A pasted log of thousands of CRLF lines, in a session without a title: the title
# and the control characters are cleaned in linear time (it took about 40 s and 20 s).
TL=$WORK/longpaste
X6=86000000-0000-4000-8000-000000000006
lp() { CLAUDE_CONFIG_DIR=$TL/claude CODEX_HOME=$TL/codex XDG_CACHE_HOME=$TL/cache XDG_DATA_HOME=$TL/data "$LETHE" "$@"; }
mkdir -p "$TL/claude/projects/-p" "$TL/codex"
awk 'BEGIN { for (i = 0; i < 8000; i++) printf "2026-11-19 10:00:00 INFO worker processed batch %d status=ok\r\n", i }' >"$TL/log"
jq -nc --rawfile t "$TL/log" --arg id "$X6" '{type: "user", uuid: "u1", cwd: "/p", sessionId: $id,
    timestamp: "2026-01-01T10:00:01.000Z", message: {role: "user", content: $t}}' >"$TL/claude/projects/-p/$X6.jsonl"
set_mtime 1700000000 "$TL/claude/projects/-p/$X6.jsonl"
start=$SECONDS
out=$(lp list 2>&1)
elapsed=$((SECONDS - start))
check "a title-less session whose prompt is a long CRLF log is indexed quickly" \
    '((elapsed < 8)) && [[ $out == *"INFO worker processed batch 0"* ]]' \
    "${elapsed}s"$'\n'"${out:0:2000}"
# shellcheck disable=SC2034 # read in the check below
cr=$'\r' start=$SECONDS
out=$(lp show "$X6" 2>&1)
elapsed=$((SECONDS - start))
check "... and shown quickly, without its carriage returns" \
    '((elapsed < 8)) && [[ $out == *"batch 7999 status=ok"* && $out != *"$cr"* ]]' "${elapsed}s"$'\n'"${out:0:2000}"
# A pasted text of 32,000 lines is shown in linear time: it took about 15 s, with jq's
# join and a reduce growing an array, both copying at each line (now under 1 s).
X7=86000000-0000-4000-8000-000000000007
awk 'BEGIN { for (i = 0; i < 32000; i++) printf "line %d of a long pasted text, ten words in it\n", i }' >"$TL/text"
jq -nc --rawfile t "$TL/text" --arg id "$X7" '{type: "user", uuid: "u1", cwd: "/p", sessionId: $id,
    timestamp: "2026-01-01T10:00:01.000Z", message: {role: "user", content: $t}}' >"$TL/claude/projects/-p/$X7.jsonl"
set_mtime 1700000000 "$TL/claude/projects/-p/$X7.jsonl"
lp list >/dev/null 2>&1
start=$SECONDS
out=$(COLUMNS=100 lp show "$X7" 2>&1)
elapsed=$((SECONDS - start))
check "a prompt of 32,000 lines is shown quickly" \
    '((elapsed < 5)) && [[ $out == *"line 0 of a long"* && $out == *"line 31999 of a long pasted text, ten words in it"* ]]' \
    "${elapsed}s"$'\n'"${out:0:2000}"

echo "rows in one jq"
# The picker's reloads, list, the deletion plan and the trash lay out their rows in
# one jq: bash took about 1.7 ms a row (3 to 4 s per reload at 2,300 sessions). The
# rows must be those of the bash code (LETHE_ROWS_IN_BASH=1), byte for byte, which
# still handles what jq cannot pass through unchanged.
TJ=$WORK/rowsjq
TJENV=(CLAUDE_CONFIG_DIR="$TJ/claude" CODEX_HOME="$TJ/codex" XDG_CACHE_HOME="$TJ/cache" XDG_DATA_HOME="$TJ/data")
mkdir -p "$TJ/claude/projects/-p" "$TJ/codex/sessions" "$TJ/st" "$TJ/proj/deep/name"
# Ages in days and a half: two runs a few seconds apart show the same.
tj_age() { printf '%d' $(($(date +%s) - $1 * 86400 - 43200)); }
tj_claude() { # tj_claude ID DAYS CWD TITLE
    local f=$TJ/claude/projects/-p/$1.jsonl
    jq -nc --arg c "$3" --arg id "$1" '{type: "user", uuid: "u1", parentUuid: null, cwd: $c, entrypoint: "cli",
        sessionId: $id, timestamp: "2026-01-01T00:00:00.000Z", message: {role: "user", content: "first prompt"}}' >"$f"
    jq -nc --arg c "$3" '{type: "assistant", uuid: "a1", parentUuid: "u1", cwd: $c, timestamp: "2026-01-01T00:00:00.000Z",
        message: {role: "assistant", model: "claude-x", content: [{type: "text", text: "answer"}]}}' >>"$f"
    [[ -z $4 ]] || jq -nc --arg t "$4" --arg id "$1" '{type: "ai-title", aiTitle: $t, sessionId: $id}' >>"$f"
    set_mtime "$(tj_age "$2")" "$f"
}
J1=91000000-0000-4000-8000-000000000001 J2=92000000-0000-4000-8000-000000000002
J3=93000000-0000-4000-8000-000000000003 J4=94000000-0000-4000-8000-000000000004
J5=95000000-0000-4000-8000-000000000005
tj_claude "$J1" 1 "$TJ/proj/deep/name" "Café ☕ 日本語のテキスト, a title long enough to be cut in any layout at all"
tj_claude "$J2" 20 / ""
tj_claude "$J3" 3 "$HOME" "naïve 🎉😀 e$(printf '\xcc\x81')clair"
tj_claude "$J4" 2 "$TJ/proj/a-project-name-longer-than-the-column" "with subagents"
tj_claude "$J5" 400 "$TJ/proj" "old enough for the trash"
mkdir -p "$TJ/claude/projects/-p/$J4/subagents"
for a in one two; do
    jq -nc '{type: "user", uuid: "s1", parentUuid: null, isSidechain: true, cwd: "/x", timestamp: "2026-01-01T00:00:00.000Z",
        message: {role: "user", content: "sub task"}}' >"$TJ/claude/projects/-p/$J4/subagents/agent-$a.jsonl"
done
printf '{"agentType":"Explore","description":"Look « around »","model":"opus","effort":"high"}' \
    >"$TJ/claude/projects/-p/$J4/subagents/agent-one.meta.json"
sqlite3 "$TJ/codex/state_5.sqlite" "
    CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT NOT NULL, created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL, source TEXT NOT NULL, model_provider TEXT NOT NULL, cwd TEXT NOT NULL,
        title TEXT NOT NULL, archived INTEGER NOT NULL DEFAULT 0, recency_at INTEGER NOT NULL DEFAULT 0,
        is_pinned INTEGER NOT NULL DEFAULT 0);
    CREATE TABLE thread_spawn_edges (parent_thread_id TEXT NOT NULL, child_thread_id TEXT NOT NULL PRIMARY KEY,
        status TEXT NOT NULL);"
tj_codex() { # tj_codex ID DAYS ARCHIVED SOURCE TITLE [PARENT] [PINNED] [nofile]
    local f=$TJ/codex/sessions/rollout-$1.jsonl ts
    ts=$(tj_age "$2")
    if [[ ${8:-} != nofile ]]; then
        printf '{"type":"session_meta","payload":{"id":"%s"}}\n' "$1" >"$f"
        set_mtime "$ts" "$f"
    fi
    sqlite3 "$TJ/codex/state_5.sqlite" "INSERT INTO threads VALUES ('$1', '$f', $ts, $ts, '$4', 'openai',
        '$TJ/proj', '$5', $3, $ts, ${7:-0});"
    [[ -z ${6:-} ]] || sqlite3 "$TJ/codex/state_5.sqlite" "INSERT INTO thread_spawn_edges VALUES ('$6', '$1', 'closed');"
}
K1=019a0000-0000-7000-8000-000000000001 K2=019a0000-0000-7000-8000-000000000002
K3=019a0000-0000-7000-8000-000000000003 K4=019a0000-0000-7000-8000-000000000004
K5=019a0000-0000-7000-8000-000000000005 K6=019a0000-0000-7000-8000-000000000006
K7=019a0000-0000-7000-8000-000000000007 K8=019a0000-0000-7000-8000-000000000008
K9=019a0000-0000-7000-8000-000000000009 K10=019a0000-0000-7000-8000-000000000010
sub='{"subagent":{}}'
tj_codex "$K1" 6 0 cli "Codex parent with a chain of subagents"
tj_codex "$K2" 5 0 "$sub" "child" "$K1"
tj_codex "$K3" 4 0 "$sub" "grandchild" "$K2"
tj_codex "$K4" 4 0 "$sub" "great-grandchild 深い" "$K3"
tj_codex "$K5" 5 1 "$sub" "archived child of an active parent" "$K1"
tj_codex "$K6" 9 0 "$sub" "its parent is gone" 019a0000-0000-7000-8000-0000000000ff
tj_codex "$K7" 30 0 "$sub" "cycle one" "$K8"
tj_codex "$K8" 31 0 "$sub" "cycle two" "$K7"
tj_codex "$K9" 70 0 exec "pinned and run by exec" "" 1
tj_codex "$K10" 8 0 vscode "transcript gone" "" 0 nofile
head -c 1500000 /dev/zero >>"$TJ/codex/sessions/rollout-$K1.jsonl"
set_mtime "$(tj_age 6)" "$TJ/codex/sessions/rollout-$K1.jsonl"
env "${TJENV[@]}" "$LETHE" delete -y "$J5" >/dev/null 2>&1
# tj_same NAME ARGS... — `lethe ARGS` prints the same with jq and with bash.
tj_same() {
    local name=$1 a b
    shift
    a=$(env "${TJENV[@]}" "$@" 2>&1) || true
    b=$(env "${TJENV[@]}" LETHE_ROWS_IN_BASH=1 "$@" 2>&1) || true
    if [[ -n $a && $a == "$b" ]]; then ok "rows in one jq: $name"; else ko "rows in one jq: $name" "$(diff <(printf '%s\n' "$a") <(printf '%s\n' "$b") | head -20)"; fi
}
# tj_rows AGENT STATUS SORT FILTER SUBAGENTS [ENV...] — a picker reload: its rows, label and sizes.
tj_rows() {
    printf '%s\n' "$1" >"$TJ/st/agent"; printf '%s\n' "$2" >"$TJ/st/status"; printf '%s\n' "$3" >"$TJ/st/sort"
    printf '%s\n' "$4" >"$TJ/st/filter"; printf '%s\n' "$5" >"$TJ/st/subagents"; : >"$TJ/st/grep"; : >"$TJ/st/dir"
    shift 5
    env "${TJENV[@]}" LETHE_STATE="$TJ/st" "$@" "$LETHE" __rows
    cat "$TJ/st/label" "$TJ/st/sizes"
}
tj_same "list" "$LETHE" list
tj_same "list --subagents" "$LETHE" list --subagents
tj_same "list --archived --subagents (a context row)" "$LETHE" list --archived --subagents
tj_same "list --sort size --subagents" "$LETHE" list --sort size --subagents
tj_same "list --sort oldest" "$LETHE" list --sort oldest
tj_same "the deletion plan" COLUMNS=150 "$LETHE" delete -n --all
tj_same "the archive plan, narrow" COLUMNS=70 "$LETHE" archive -n --all
for view in "all all recent all hidden" "all all size all shown" "all all oldest all shown" \
    "codex archived recent all hidden" "all all recent trash hidden"; do
    # shellcheck disable=SC2086 # the five words of the view
    a=$(tj_rows $view NO_COLOR= FZF_COLUMNS=200 LETHE_COLUMNS=1) b=$(tj_rows $view NO_COLOR= FZF_COLUMNS=200 LETHE_COLUMNS=1 LETHE_ROWS_IN_BASH=1)
    check "rows in one jq: picker, $view" '[[ $(wc -l <<<"$a") -ge 3 && $a == "$b" ]]' "$(diff <(printf '%s\n' "$a") <(printf '%s\n' "$b") | head -20)"
done
# shellcheck disable=SC2086
a=$(tj_rows all all recent all shown NO_COLOR= FZF_COLUMNS=50) b=$(tj_rows all all recent all shown NO_COLOR= FZF_COLUMNS=50 LETHE_ROWS_IN_BASH=1)
check "rows in one jq: picker at 50 columns" '[[ $a == "$b" ]]' "$(diff <(printf '%s\n' "$a") <(printf '%s\n' "$b") | head -20)"
if command -v python3 >/dev/null 2>&1; then
    # On a terminal: colors, and the widths of the id and title columns.
    tj_tty() { # tj_tty COLUMNS ENV...
        local cols=$1
        shift
        env "${TJENV[@]}" NO_COLOR= "$@" python3 - "$cols" "$LETHE" list --subagents <<'TTY'
import fcntl, os, pty, struct, sys, termios
pid, fd = pty.fork()
if pid == 0:
    fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", 40, int(sys.argv[1]), 0, 0))
    os.dup2(os.open(os.devnull, os.O_WRONLY), 2)
    os.execv(sys.argv[2], sys.argv[2:])
out = b""
while True:
    try:
        data = os.read(fd, 65536)
    except OSError:
        break
    if not data:
        break
    out += data
os.waitpid(pid, 0)
sys.stdout.buffer.write(out)
TTY
    }
    for cols in 70 130; do
        a=$(tj_tty "$cols") b=$(tj_tty "$cols" LETHE_ROWS_IN_BASH=1)
        check "rows in one jq: list on a terminal of $cols columns" '[[ $a == *$'"'"'\e['"'"'* && $a == "$b" ]]' \
            "$(diff <(printf '%s\n' "$a") <(printf '%s\n' "$b") | head -20)"
    done
fi
# The cause: no bash function runs per row any more (format_row, fit, tree_emit...).
tj_trace() { # tj_trace ENV... — lines bash runs in the per-row functions, for list and a reload
    printf 'all\n' >"$TJ/st/agent"; printf 'all\n' >"$TJ/st/status"; printf 'recent\n' >"$TJ/st/sort"
    printf 'all\n' >"$TJ/st/filter"; printf 'shown\n' >"$TJ/st/subagents"
    {
        env "${TJENV[@]}" "$@" PS4='+${FUNCNAME[0]:-} ' bash -x "$LETHE" list --subagents 2>&1 >/dev/null
        env "${TJENV[@]}" "$@" LETHE_STATE="$TJ/st" PS4='+${FUNCNAME[0]:-} ' bash -x "$LETHE" __rows 2>&1 >/dev/null
    } | grep -cE '^\++(format_row|fit|fit_tail|char_width|human_age|tree_emit|tree_hide|tree_measure) ' || true
}
n_jq=$(tj_trace) n_bash=$(tj_trace LETHE_ROWS_IN_BASH=1)
check "rows in one jq: no bash function runs per row" '((n_jq == 0 && n_bash > 100))' "jq: $n_jq, bash: $n_bash"
# fetch_rows too: the lines bash runs to fetch the rows do not grow with them (they
# grew by about 40 a row, 0.5 s at 2,300 sessions).
TK=$WORK/rowsjq-more
cp -a "$TJ" "$TK"
TKENV=(CLAUDE_CONFIG_DIR="$TK/claude" CODEX_HOME="$TK/codex" XDG_CACHE_HOME="$TK/cache" XDG_DATA_HOME="$TK/data")
rm -rf "$TK/cache" "$TK/st/claude-index"
sqlite3 "$TK/codex/state_5.sqlite" "UPDATE threads SET rollout_path = replace(rollout_path, '$TJ/', '$TK/'),
    cwd = replace(cwd, '$TJ/', '$TK/');"
tk_fetch() { # tk_fetch ENV... — lines bash runs in fetch_rows and what it calls, for list and a reload
    printf 'all\n' >"$TK/st/agent"; printf 'all\n' >"$TK/st/status"; printf 'recent\n' >"$TK/st/sort"
    printf 'all\n' >"$TK/st/filter"; printf 'shown\n' >"$TK/st/subagents"; : >"$TK/st/grep"; : >"$TK/st/dir"
    {
        env "${TKENV[@]}" "$@" PS4='+${FUNCNAME[0]:-} ' bash -x "$LETHE" list --subagents 2>&1 >/dev/null
        env "${TKENV[@]}" "$@" LETHE_STATE="$TK/st" PS4='+${FUNCNAME[0]:-} ' bash -x "$LETHE" __rows 2>&1 >/dev/null
    } | grep -cE '^\++(fetch_rows|fetch_jq|dir_gone|session_gone|codex_origin) ' || true
}
env "${TKENV[@]}" "$LETHE" list >/dev/null 2>&1
f_jq=$(tk_fetch) f_bash=$(tk_fetch LETHE_ROWS_IN_BASH=1)
for n in 1 2 3 4 5 6 7 8 9 10 11 12; do
    id=96000000-0000-4000-8000-0000000000$((10 + n))
    sed "s/$J1/$id/g" "$TK/claude/projects/-p/$J1.jsonl" >"$TK/claude/projects/-p/$id.jsonl"
    id=019a0000-0000-7000-8000-0000000001$((10 + n))
    cp "$TK/codex/sessions/rollout-$K9.jsonl" "$TK/codex/sessions/rollout-$id.jsonl"
    sqlite3 "$TK/codex/state_5.sqlite" "INSERT INTO threads SELECT '$id', replace(rollout_path, '$K9', '$id'), created_at,
        updated_at, source, model_provider, cwd, title || ' $n', archived, recency_at, 0 FROM threads WHERE id = '$K9';"
done
env "${TKENV[@]}" "$LETHE" list >/dev/null 2>&1
f_jq2=$(tk_fetch) f_bash2=$(tk_fetch LETHE_ROWS_IN_BASH=1)
# (Less than a line per session: the traces of a pipeline can run into each other.)
check "fetch_rows in one jq: no bash line runs per row" '((f_jq2 - f_jq < 24 && f_jq - f_jq2 < 24 && f_bash2 > f_bash + 24 * 10))' \
    "jq: $f_jq then $f_jq2 with 24 more sessions; bash: $f_bash then $f_bash2"
a=$(env "${TKENV[@]}" "$LETHE" list --subagents 2>/dev/null) b=$(env "${TKENV[@]}" LETHE_ROWS_IN_BASH=1 "$LETHE" list --subagents 2>/dev/null)
check "fetch_rows in one jq: the same rows as in bash" '[[ $a == *"Codex parent"* && $a == "$b" ]]' \
    "$(diff <(printf '%s\n' "$a") <(printf '%s\n' "$b") | head -20)"

echo "picker reloads and the index"
# Each reload checked every transcript against the index (0.4 s at 2,300
# sessions). It now skips that check while nothing it reads has changed; what
# changes on disk, or what lethe itself does, is seen at the next reload.
reset_fixture
export LETHE_STATE=$WORK/reloads LETHE_FILTERS=""
rm -rf "$LETHE_STATE" && mkdir -p "$LETHE_STATE"
printf 'all\n' >"$LETHE_STATE/agent"; printf 'all\n' >"$LETHE_STATE/status"; printf 'recent\n' >"$LETHE_STATE/sort"
printf 'all\n' >"$LETHE_STATE/filter"; : >"$LETHE_STATE/grep"; : >"$LETHE_STATE/dir"
# checks: how many indexed sessions the reload compared with their transcripts.
reload() { CHECKS=$(PS4='+${FUNCNAME[0]:-} ' bash -x "$LETHE" __rows 2>&1 >"$WORK/reload.out" | grep -c '^+*init_claude known\[') || true; }
reload_ids() { cut -f 1 "$WORK/reload.out" | sort | tr '\n' ' '; }
reload
first=$CHECKS
reload
reload
check "reload: nothing changed, the index is not checked again" '((first > 0 && CHECKS == 0))' "first: $first, then: $CHECKS"
N1=44444444-0000-4000-8000-000000000010
claude_session "$N1" 2 "$PROJ" "Added between reloads" "a new one"
reload
check "reload: a session added since is listed" '[[ $(reload_ids) == *"$N1"* ]] && grep -q "Added between reloads" "$WORK/reload.out"' \
    "$(reload_ids)"
reload
printf '{"type":"ai-title","aiTitle":"Renamed between reloads","sessionId":"%s"}\n' "$N1" >>"$CPROJ/$N1.jsonl"
set_mtime "$(($(date +%s) - 86400))" "$CPROJ/$N1.jsonl"
reload
check "reload: a session written to since shows what changed" 'grep -q "Renamed between reloads" "$WORK/reload.out"' \
    "$(grep "$N1" "$WORK/reload.out")"
reload
rm -f "$CPROJ/$N1.jsonl"
reload
check "reload: a session removed since is gone" '[[ $(reload_ids) != *"$N1"* && $(reload_ids) == *"$G"* ]]' "$(reload_ids)"
reload
sqlite3 "$DB" "UPDATE threads SET archived = 1 WHERE id = '$B';"
printf 'archived\n' >"$LETHE_STATE/status"
reload
check "reload: a session archived since is in the archived view" '[[ $(reload_ids) == *"$B"* ]]' "$(reload_ids)"
printf 'all\n' >"$LETHE_STATE/status"
reload && reload
"$LETHE" delete -y "$G" >/dev/null 2>&1
reload
check "reload: a session lethe deleted is gone" '[[ ! -e $CPROJ/$G.jsonl && $(reload_ids) != *"$G"* ]]' "$(reload_ids)"
reload
"$LETHE" trash restore "$G" >/dev/null 2>&1
reload
check "reload: a session lethe restored is back" '[[ -e $CPROJ/$G.jsonl && $(reload_ids) == *"$G"* ]]' "$(reload_ids)"
reload
"$LETHE" archive -y "$A" >/dev/null 2>&1
printf 'archived\n' >"$LETHE_STATE/status"
reload
check "reload: a session lethe archived is in the archived view" 'archived "$A" && [[ $(reload_ids) == *"$A"* ]]' "$(reload_ids)"
printf 'all\n' >"$LETHE_STATE/status"
# A session written to a moment ago gets its ⑂ count once quiet (10 minutes): a
# reload after that time indexes it again, though nothing changed on disk.
N2=44444444-0000-4000-8000-000000000011
{
    entry() { printf '{"type":"%s","uuid":"%s","parentUuid":%s,"cwd":"%s","timestamp":"2026-01-01T10:00:00.000Z","message":{"role":"%s","model":"claude-test-1","content":%s}}\n' "$1" "$2" "$3" "$PROJ" "$1" "$4"; }
    entry user u1 null '"first question"'
    entry assistant a1 '"u1"' '[{"type":"text","text":"first answer"}]'
    entry user u2 '"a1"' '"abandoned prompt"'
    entry user u2b '"a1"' '"kept prompt"'
    entry assistant a2 '"u2b"' '[{"type":"text","text":"kept reply"}]'
    printf '{"type":"ai-title","aiTitle":"Quiet now","sessionId":"%s"}\n' "$N2"
} >"$CPROJ/$N2.jsonl"
set_mtime "$(($(date +%s) - 597))" "$CPROJ/$N2.jsonl"
reload
reload
before=$(grep -c "⑂1 Quiet now" "$WORK/reload.out" || true)
sleep 4
reload
check "reload: a session that has become quiet gets its ⑂ count" 'grep -q "⑂1 Quiet now" "$WORK/reload.out"' \
    "before: $before; $(grep "$N2" "$WORK/reload.out")"
unset LETHE_STATE LETHE_FILTERS

echo
printf '%d passed, %d failed\n' "$passed" "$failed"
((failed == 0))
