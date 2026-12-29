#!/bin/bash
# Probe the protection boundaries of the UF_IMMUTABLE (uchg) flag on macOS.
# Evidence for PRD section 5.3; the recorded run is in Docs/probes/lock-probe-macos-27.3.md.
# Works in a throwaway directory under /tmp and clears every flag it set before exiting.
# No `set -e`: failures are expected and must be captured.

set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BASE="$(mktemp -d /tmp/gatefs-probe.XXXXXX)"
ROOT="$BASE/lock"
mkdir -p "$ROOT"
cd "$ROOT" || exit 1

run() {
    # run <id> <desc> <command-string>
    local id="$1" desc="$2" cmd="$3"
    local out rc
    out=$( (cd "$ROOT" && eval "$cmd") 2>&1 )
    rc=$?
    printf 'CASE %s %s\n' "$id" "$desc"
    printf '  cmd: %s\n' "$cmd"
    printf '  rc: %d\n' "$rc"
    if [ -n "$out" ]; then
        while IFS= read -r line; do
            printf '  out: %s\n' "$line"
        done <<< "$out"
    fi
}

show_file() {
    # show_file <path> <label>
    local f="$1" label="$2"
    if [ -e "$f" ]; then
        printf '  %s: ' "$label"
        stat -f 'inode=%i flags=%f' "$f"
        if [ -f "$f" ]; then
            printf '  %s content: [%s]\n' "$label" "$(cat "$f")"
        fi
        printf '  %s ls -lO: %s\n' "$label" "$(ls -ldO "$f")"
    else
        printf '  %s: MISSING\n' "$label"
    fi
}

printf '===== PREPARE =====\n'
rm -rf dir cfg.json cfg.json.moved cfg.json.tmp .cfg* link hard parent parent-moved 2>/dev/null
mkdir -p dir
printf 'orig\n' > dir/f.txt
printf 'orig\n' > dir/g.txt
printf 'cfg\n' > cfg.json
printf 'baseline cfg.json: '
stat -f 'inode=%i flags=%f' cfg.json

printf '\n===== A. FILE-LEVEL IMMUTABLE (chflags uchg cfg.json) =====\n'
run A0 "set uchg on cfg.json" "chflags uchg cfg.json"
show_file cfg.json "after-lock"

run A1 "direct overwrite" "printf 'new\\n' > cfg.json"
show_file cfg.json "A1"

run A2 "append" "printf 'more\\n' >> cfg.json"
show_file cfg.json "A2"

run A3 "truncate" ": > cfg.json"
show_file cfg.json "A3"

run A4 "delete" "rm cfg.json"
show_file cfg.json "A4"

run A5 "temp file + mv replace" "printf 'tmp\\n' > cfg.json.tmp && mv -f cfg.json.tmp cfg.json"
show_file cfg.json "A5"
show_file cfg.json.tmp "A5-tmp"

run A6 "rename/move away" "mv cfg.json cfg.json.moved"
show_file cfg.json "A6"
show_file cfg.json.moved "A6-moved"

run A7 "python atomic replace (spec snippet as written)" "python3 -c \"import os,tempfile; d=tempfile.mkstemp(dir='.',prefix='.cfg'); os.write(d,b'py'); os.close(d); os.replace(d,'cfg.json')\""
show_file cfg.json "A7"

run A7b "python atomic replace (corrected: unpack mkstemp tuple)" "python3 -c \"import os,tempfile; fd,p=tempfile.mkstemp(dir='.',prefix='.cfg'); os.write(fd,b'py'); os.close(fd); os.replace(p,'cfg.json')\""
show_file cfg.json "A7b"
printf '  A7 leftovers: %s\n' "$(ls -lO .cfg* 2>&1)"

run A8 "Swift Foundation atomic write" "swift $SCRIPT_DIR/atomic.swift"
show_file cfg.json "A8"

run A9 "verify content and inode after A1-A8" "stat -f 'inode=%i flags=%f' cfg.json; cat cfg.json"
show_file cfg.json "A9"

run A10 "clear uchg then overwrite" "chflags nouchg cfg.json && printf 'new\\n' > cfg.json"
show_file cfg.json "A10"

printf '\n===== B. DIRECTORY-LEVEL IMMUTABLE (chflags uchg dir) =====\n'
run B0 "prepare fresh dir and lock it" "chflags nouchg cfg.json 2>/dev/null; chflags -R nouchg dir 2>/dev/null; rm -rf dir; mkdir -p dir; printf 'orig\\n' > dir/f.txt; printf 'orig\\n' > dir/g.txt; chflags uchg dir; stat -f 'dir inode=%i flags=%f' dir; ls -ldO dir"
show_file dir/f.txt "B-prep-f"

run B1 "create new file inside locked dir" "printf 'x\\n' > dir/new.txt"
show_file dir/new.txt "B1"

run B2 "delete existing child file" "rm dir/f.txt"
show_file dir/f.txt "B2"

run B3 "rename existing child file" "mv dir/f.txt dir/f2.txt"
show_file dir/f.txt "B3-old"
show_file dir/f2.txt "B3-new"

run B4 "modify content of existing child file" "printf 'edited\\n' > dir/f.txt"
show_file dir/f.txt "B4"

run B5 "rename the locked directory itself" "mv dir dir-moved"
show_file dir "B5-orig"
show_file dir-moved "B5-moved"
if [ -d dir-moved ]; then
    run B5b "move directory back" "mv dir-moved dir"
else
    run B5b "move directory back (skipped: dir-moved does not exist)" "true"
fi
show_file dir "B5b"

run B6 "delete locked directory recursively" "rm -rf dir"
show_file dir "B6"

# If B6 unexpectedly succeeded, recreate a locked dir so B7/B8 can still run.
if [ ! -d dir ]; then
    run B6r "recreate locked dir after unexpected deletion" "mkdir -p dir; printf 'orig\\n' > dir/f.txt; printf 'orig\\n' > dir/g.txt; chflags uchg dir"
fi

run B7 "nested create inside locked dir" "mkdir -p dir/sub && printf 'x\\n' > dir/sub/x.txt"
show_file dir/sub "B7-sub"
show_file dir/sub/x.txt "B7-x"

if [ -d dir/sub ]; then
    run B8 "delete subtree under locked dir" "rm -rf dir/sub"
    show_file dir/sub "B8"
else
    run B8 "delete subtree (skipped: sub not created by B7)" "rm -rf dir/sub"
    show_file dir/sub "B8"
fi

run B9 "unlock dir after B tests" "chflags -R nouchg dir 2>/dev/null; chflags nouchg dir 2>/dev/null; stat -f 'dir flags=%f' dir"
run Bess "verify B4 final content" "cat dir/f.txt 2>&1; ls -ldO dir/f.txt 2>&1"

run B8alt "pre-existing subtree under locked dir: rm -rf dir/sub" "chflags nouchg dir; mkdir -p dir/sub; printf 'x\\n' > dir/sub/x.txt; chflags uchg dir; rm -rf dir/sub; echo rm_rc=\$?; ls -ldO dir/sub 2>&1; chflags -R nouchg dir; stat -f 'dir flags=%f' dir; stat -f 'sub flags=%f' dir/sub 2>&1"

printf '\n===== C. OPEN HANDLES AND MAPPINGS =====\n'
run C0 "prepare unlocked cfg.json with orig" "chflags nouchg cfg.json 2>/dev/null; rm -rf cfg.json.moved cfg.json.tmp .cfg* link hard 2>/dev/null; printf 'orig\\n' > cfg.json; stat -f 'inode=%i flags=%f' cfg.json"
show_file cfg.json "C-prep"

run C1 "C1: open write handle then set uchg then write via handle" "swift $SCRIPT_DIR/handle.swift"
show_file cfg.json "C1"

run C2 "C2: writable mmap then set uchg then write via mapping" "chflags nouchg cfg.json 2>/dev/null; printf 'orig\\n' > cfg.json; swift $SCRIPT_DIR/mmap.swift"
show_file cfg.json "C2"
run C2b "unlock and reset cfg.json" "chflags nouchg cfg.json 2>/dev/null; printf 'orig\\n' > cfg.json; stat -f 'flags=%f' cfg.json"

printf '\n===== D. PARENT MOVE AND FLAG SEMANTICS =====\n'
run D0 "prepare parent/c.txt" "rm -rf parent parent-moved; mkdir -p parent; printf 'orig\\n' > parent/c.txt"

run D1 "lock file then move parent dir" "chflags uchg parent/c.txt && mv parent parent-moved"
show_file parent/c.txt "D1-orig"
show_file parent-moved/c.txt "D1-moved"
run D1b "move parent back" "mv parent-moved parent"
show_file parent/c.txt "D1b"

run D2a "set nodump only (file currently uchg from D1)" "chflags nodump parent/c.txt"
show_file parent/c.txt "D2a"
run D2b "set uchg on top of nodump" "chflags uchg parent/c.txt"
show_file parent/c.txt "D2b"
run D2c "clear uchg" "chflags nouchg parent/c.txt"
show_file parent/c.txt "D2c"

run D3a "Swift chflags(UF_IMMUTABLE | UF_NODUMP)" "chflags nouchg parent/c.txt; swift -e 'import Darwin; let r = chflags(\"parent/c.txt\", UInt32(UF_IMMUTABLE | UF_NODUMP)); print(\"rc=\\(r) errno=\\(errno)\")'; stat -f 'flags=%f' parent/c.txt"
show_file parent/c.txt "D3a"
run D3b "Swift chflags(UF_IMMUTABLE) only" "swift -e 'import Darwin; let r = chflags(\"parent/c.txt\", UInt32(UF_IMMUTABLE)); print(\"rc=\\(r) errno=\\(errno)\")'; stat -f 'flags=%f' parent/c.txt"
show_file parent/c.txt "D3b"
run D3c "CLI chflags uchg (does it preserve nodump?)" "chflags nouchg parent/c.txt; chflags nodump parent/c.txt; stat -f 'before-cli-uchg flags=%f' parent/c.txt; chflags uchg parent/c.txt; stat -f 'after-cli-uchg flags=%f' parent/c.txt"
show_file parent/c.txt "D3c"
run D3d "clear all flags on parent/c.txt (chflags 0)" "chflags nouchg parent/c.txt 2>/dev/null; chflags nodump parent/c.txt 2>/dev/null; chflags nouchg parent/c.txt 2>/dev/null; echo before=\$(stat -f '%f' parent/c.txt); chflags 0 parent/c.txt; echo after=\$(stat -f '%f' parent/c.txt)"

run D4a "record inode and flags before/after chflags" "printf 'orig\\n' > parent/d.txt; stat -f 'before inode=%i flags=%f' parent/d.txt; chflags uchg parent/d.txt; stat -f 'locked inode=%i flags=%f' parent/d.txt; chflags nouchg parent/d.txt; stat -f 'unlocked inode=%i flags=%f' parent/d.txt"

printf '\n===== E. SYMLINKS AND HARDLINKS =====\n'
run E0 "prepare unlocked cfg.json with orig" "chflags nouchg cfg.json 2>/dev/null; chflags nouchg link 2>/dev/null; rm -f link hard; printf 'orig\\n' > cfg.json; stat -f 'cfg inode=%i flags=%f' cfg.json"

run E1a "symlink then chflags uchg link (default follow?)" "ln -s cfg.json link && chflags uchg link; ls -lO link cfg.json; stat -f 'link flags=%f' link; stat -f 'cfg flags=%f' cfg.json"
run E1b "chflags -h uchg link (no-follow)" "chflags -h uchg link; echo rc=\$?; ls -lO link cfg.json; stat -f 'link flags=%f' link 2>&1; stat -f 'cfg flags=%f' cfg.json 2>&1"
run E1c "cleanup symlink flags and link" "chflags -h nouchg link 2>/dev/null; chflags nouchg cfg.json 2>/dev/null; rm -f link; stat -f 'cfg flags=%f' cfg.json"

run E2 "hardlink shares inode: lock hard, write cfg.json" "chflags nouchg cfg.json 2>/dev/null; printf 'orig\\n' > cfg.json; ln cfg.json hard; stat -f 'cfg inode=%i flags=%f' cfg.json; stat -f 'hard inode=%i flags=%f' hard; chflags uchg hard; stat -f 'after-lock-hard cfg flags=%f' cfg.json; stat -f 'after-lock-hard hard flags=%f' hard; printf 'x\\n' > cfg.json; echo write_rc=\$?; cat cfg.json"
show_file cfg.json "E2"
run E2b "cleanup hardlink flags" "chflags nouchg hard 2>/dev/null; chflags nouchg cfg.json 2>/dev/null; rm -f hard; stat -f 'cfg flags=%f' cfg.json"

printf '\n===== F. CLEANUP =====\n'
run F1 "clear all flags recursively under lock" "chflags -R nouchg $ROOT 2>&1; echo rc=\$?"
run F2 "list lingering flags (informational)" "find $ROOT -exec stat -f '%N flags=%f' {} \\; 2>/dev/null"
printf 'F3 remove lock dir: '
rm -rf "$ROOT" && echo "rc=0 (removed)" || echo "rc=$? (failed)"
if [ -e "$ROOT" ]; then echo "  lock dir STILL EXISTS"; else echo "  lock dir removed"; fi
rmdir "$BASE" 2>/dev/null && echo "  base dir removed" || echo "  base dir $BASE left behind"
