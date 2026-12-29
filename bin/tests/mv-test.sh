#!/bin/sh
# Tests for the mv wrapper that keeps zoxide's database in sync.
#
# The tests use an isolated _ZO_DATA_DIR and never touch the user's database.
# Set MV_WRAPPER_BENCH_ITERS to change the latency sample size, and
# MV_WRAPPER_MAX_OVERHEAD_MS to change the allowed fast-path overhead.

set -eu

_script_dir=$(dirname "$0")
case $_script_dir in
/*) SCRIPT_DIR=$_script_dir ;;
*) SCRIPT_DIR=$PWD/$_script_dir ;;
esac
SCRIPT_DIR=$(cd -P "$SCRIPT_DIR" && pwd)
WRAPPER=$(cd -P "$SCRIPT_DIR/.." && pwd)/mv
ORIG_PATH=$PATH

find_real_mv() {
	_fr_path=$ORIG_PATH
	_fr_done=0
	while [ "$_fr_done" -eq 0 ]; do
		case $_fr_path in
		*:*)
			_fr_dir=${_fr_path%%:*}
			_fr_path=${_fr_path#*:}
			;;
		*)
			_fr_dir=$_fr_path
			_fr_path=
			_fr_done=1
			;;
		esac
		[ -n "$_fr_dir" ] || _fr_dir=.
		_fr_candidate=$_fr_dir/mv
		[ -f "$_fr_candidate" ] || continue
		[ -x "$_fr_candidate" ] || continue
		if grep -q -F -e '# mv-zoxide-wrapper' "$_fr_candidate" 2>/dev/null; then
			continue
		fi
		printf '%s\n' "$_fr_candidate"
		return 0
	done
	return 1
}

REAL_MV=$(find_real_mv) || {
	printf 'FAIL: cannot locate the real mv\n' >&2
	exit 1
}

ZOXIDE=$(command -v zoxide) || {
	printf 'SKIP: zoxide is not installed\n'
	exit 0
}

TMP_ROOT=$(mktemp -d)
trap 'rm -rf "$TMP_ROOT"' 0 HUP INT TERM
HOME=$TMP_ROOT/home
export HOME
mkdir -p "$HOME"
unset _ZO_DATA_DIR _ZO_EXCLUDE_DIRS _ZO_MAXAGE _ZO_RESOLVE_SYMLINKS \
	_ZO_ECHO _ZO_FZF_OPTS MV_REAL POSIXLY_CORRECT 2>/dev/null || :

fail() {
	printf 'FAIL: %s\n' "$*" >&2
	exit 1
}

pass() {
	printf 'ok - %s\n' "$*"
}

set_db() {
	_ZO_DATA_DIR=$1
	export _ZO_DATA_DIR
	mkdir -p "$_ZO_DATA_DIR"
}

find_fixture_mv() {
	_ff_attr=$1
	_ff_override=${2:-}
	if [ -n "$_ff_override" ]; then
		if [ -x "$_ff_override" ]; then
			printf '%s\n' "$_ff_override"
			return 0
		fi
		return 1
	fi
	if ! command -v nix >/dev/null 2>&1; then
		return 1
	fi
	_ff_out=$(nix build --no-link --print-out-paths "nixpkgs#$_ff_attr" 2>/dev/null) || _ff_out=
	if [ -n "$_ff_out" ] && [ -x "$_ff_out/bin/mv" ]; then
		printf '%s\n' "$_ff_out/bin/mv"
		return 0
	fi
	return 1
}

db_has() {
	"$ZOXIDE" query -l -a | grep -F -x -e "$1" >/dev/null 2>&1
}

score_of() {
	"$ZOXIDE" query -l -a --score --base-dir "$1" |
		awk -v p="$1" '
			{
				path = $0
				sub(/^[[:space:]]*[^[:space:]]+[[:space:]]+/, "", path)
				if (path == p) print $1
			}'
}

assert_score_close() {
	[ -n "$1" ] || fail 'could not read score before move'
	[ -n "$2" ] || fail 'could not read score after move'
	awk -v a="$1" -v b="$2" '
		BEGIN { d = a - b; if (d < 0) d = -d; exit !(d < 0.2) }' ||
		fail "score changed from $1 to $2"
}

assert_has() {
	db_has "$1" || fail "database missing $1"
}

assert_lacks() {
	if db_has "$1"; then
		fail "database still contains $1"
	fi
}

test_rename_directory() {
	_case=$TMP_ROOT/rename
	mkdir -p "$_case/src/child/grand" "$_case/dest"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/src" "$_case/src/child" "$_case/src/child/grand"

	"$WRAPPER" "$_case/src" "$_case/dest/moved"

	assert_has "$_case/dest/moved"
	assert_has "$_case/dest/moved/child"
	assert_has "$_case/dest/moved/child/grand"
	assert_lacks "$_case/src"
	assert_lacks "$_case/src/child"
	pass 'rename directory repairs nested entries'
}

test_target_directory() {
	_case=$TMP_ROOT/target
	mkdir -p "$_case/src/child" "$_case/dest"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/src" "$_case/src/child"

	"$WRAPPER" -t "$_case/dest" "$_case/src"

	assert_has "$_case/dest/src"
	assert_has "$_case/dest/src/child"
	assert_lacks "$_case/src"
	pass '-t/--target-directory repairs entries'
}

test_target_directory_abbreviation() {
	_case=$TMP_ROOT/abbrev
	mkdir -p "$_case/src/child" "$_case/dest"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/src" "$_case/src/child"

	"$WRAPPER" --target-dir "$_case/dest" "$_case/src"

	assert_has "$_case/dest/src"
	assert_has "$_case/dest/src/child"
	assert_lacks "$_case/src"
	pass 'abbreviated GNU long option repairs entries'
}

test_no_clobber() {
	_case=$TMP_ROOT/noclobber
	mkdir -p "$_case/src/child" "$_case/dest/src"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/src" "$_case/src/child"

	"$WRAPPER" -n "$_case/src" "$_case/dest"

	[ -d "$_case/src" ] || fail 'source disappeared despite -n'
	assert_has "$_case/src"
	assert_has "$_case/src/child"
	assert_lacks "$_case/dest/src"
	pass '-n leaves database and source alone'
}

test_no_target_directory() {
	_case=$TMP_ROOT/notarget
	mkdir -p "$_case/src/child" "$_case/dest/occupied"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/src" "$_case/src/child"

	if "$WRAPPER" -T "$_case/src" "$_case/dest" >/dev/null 2>&1; then
		fail '-T unexpectedly replaced a non-empty destination directory'
	fi

	assert_has "$_case/src"
	assert_has "$_case/src/child"
	pass '-T failure leaves database untouched'
}

test_no_target_directory_success() {
	for _flag in -T --no-target-directory; do
		case $_flag in
		-T) _label=T ;;
		*) _label=long ;;
		esac
		_case=$TMP_ROOT/notarget-success-$_label
		mkdir -p "$_case/src/child" "$_case/dest"
		set_db "$_case/db"
		"$ZOXIDE" add "$_case/src" "$_case/src/child"

		"$WRAPPER" "$_flag" "$_case/src" "$_case/dest"

		assert_has "$_case/dest"
		assert_has "$_case/dest/child"
		assert_lacks "$_case/src"
	done
	pass '-T/--no-target-directory rename treats the destination as a normal path'
}

test_file_move_is_transparent() {
	_case=$TMP_ROOT/file
	mkdir -p "$_case/keep"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/keep"
	printf 'data\n' >"$_case/file"

	"$WRAPPER" "$_case/file" "$_case/file2"

	[ -f "$_case/file2" ] || fail 'file was not moved'
	assert_has "$_case/keep"

	if "$WRAPPER" "$_case/missing" "$_case/nope" >/dev/null 2>&1; then
		fail 'missing source unexpectedly succeeded'
	fi

	_output=$("$WRAPPER" --help 2>&1) || fail 'mv --help failed'
	case $_output in
	*Usage:*) ;;
	*) fail 'mv --help output was not passed through' ;;
	esac

	_output=$("$WRAPPER" -v "$_case/file2" "$_case/file3" 2>&1) ||
		fail 'verbose move failed'
	case $_output in
	*file2*) ;;
	*) fail 'mv verbose output was not passed through' ;;
	esac
	[ -f "$_case/file3" ] || fail 'verbose move did not move the file'
	pass 'file moves and mv output/status pass through'
}

test_fast_path_does_not_call_zoxide() {
	_case=$TMP_ROOT/fastpath
	mkdir -p "$_case/bin"
	set_db "$_case/db"
	printf '#!/bin/sh\n: > "%s"\nexit 1\n' "$_case/zoxide-called" >"$_case/bin/zoxide"
	chmod +x "$_case/bin/zoxide"
	printf 'data\n' >"$_case/file"

	_saved_path=$PATH
	PATH=$_case/bin:$PATH
	export PATH
	"$WRAPPER" "$_case/file" "$_case/file2"
	PATH=$_saved_path
	export PATH

	[ -f "$_case/file2" ] || fail 'file was not moved'
	[ ! -e "$_case/zoxide-called" ] || fail 'file move invoked zoxide'
	pass 'file moves take the fast path and do not invoke zoxide'
}

test_target_directory_forms() {
	_mode=$1
	_case=$TMP_ROOT/target-form-$_mode
	mkdir -p "$_case/src/child" "$_case/dest"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/src" "$_case/src/child"

	case $_mode in
	equals) "$WRAPPER" --target-directory="$_case/dest" "$_case/src" ;;
	attached) "$WRAPPER" "-t$_case/dest" "$_case/src" ;;
	esac

	assert_has "$_case/dest/src"
	assert_has "$_case/dest/src/child"
	assert_lacks "$_case/src"
	pass "$_mode target-directory form repairs entries"
}

test_suffix_argument() {
	_mode=$1
	_case=$TMP_ROOT/suffix-$_mode
	mkdir -p "$_case/src/child" "$_case/dest"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/src" "$_case/src/child"

	case $_mode in
	short) "$WRAPPER" -S .bak "$_case/src" "$_case/dest" ;;
	long) "$WRAPPER" --suffix .bak "$_case/src" "$_case/dest" ;;
	equals) "$WRAPPER" --suffix=.bak "$_case/src" "$_case/dest" ;;
	esac

	assert_has "$_case/dest/src"
	assert_has "$_case/dest/src/child"
	assert_lacks "$_case/src"
	pass "$_mode suffix argument is consumed"
}

test_short_option_cluster() {
	_case=$TMP_ROOT/cluster
	mkdir -p "$_case/src/child" "$_case/dest"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/src" "$_case/src/child"

	"$WRAPPER" -vt "$_case/dest" "$_case/src" >/dev/null 2>&1 ||
		fail 'clustered -vt move failed'

	assert_has "$_case/dest/src"
	assert_has "$_case/dest/src/child"
	assert_lacks "$_case/src"
	pass 'clustered short options consume the following target directory'
}

test_no_clobber_multiple() {
	_case=$TMP_ROOT/noclobber-multi
	mkdir -p "$_case/src1/child" "$_case/src2/child" "$_case/dest/src2"
	printf 'keep\n' >"$_case/dest/src2/marker"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/src1" "$_case/src1/child" \
		"$_case/src2" "$_case/src2/child"

	"$WRAPPER" -n "$_case/src1" "$_case/src2" "$_case/dest"

	assert_has "$_case/dest/src1"
	assert_has "$_case/dest/src1/child"
	assert_lacks "$_case/src1"
	assert_has "$_case/src2"
	assert_has "$_case/src2/child"
	assert_lacks "$_case/dest/src2"
	[ -f "$_case/dest/src2/marker" ] || fail 'skipped source overwrote destination'
	pass 'no-clobber repairs only the sources that moved'
}

test_multiple_sources_into_directory() {
	_case=$TMP_ROOT/multi
	mkdir -p "$_case/one/child" "$_case/two/child" "$_case/dest"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/one" "$_case/one/child" \
		"$_case/two" "$_case/two/child"

	"$WRAPPER" "$_case/one" "$_case/two" "$_case/dest"

	assert_has "$_case/dest/one"
	assert_has "$_case/dest/one/child"
	assert_has "$_case/dest/two"
	assert_has "$_case/dest/two/child"
	assert_lacks "$_case/one"
	assert_lacks "$_case/two"
	pass 'multiple source directories repair into an existing destination'
}

test_no_zoxide() {
	_case=$TMP_ROOT/no-zoxide
	mkdir -p "$_case/src/child" "$_case/dest"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/src" "$_case/src/child"

	PATH=/nonexistent MV_REAL=$REAL_MV \
		"$WRAPPER" "$_case/src" "$_case/dest/moved"

	[ -d "$_case/dest/moved/child" ] || fail 'move failed without zoxide'
	assert_has "$_case/src"
	assert_has "$_case/src/child"
	pass 'missing zoxide leaves database untouched and still moves'
}

test_relative_paths() {
	_case=$TMP_ROOT/relative
	mkdir -p "$_case/src/child" "$_case/dest"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/src" "$_case/src/child"

	(cd "$_case" && "$WRAPPER" src dest/moved)

	assert_has "$_case/dest/moved"
	assert_has "$_case/dest/moved/child"
	assert_lacks "$_case/src"
	pass 'relative source/target paths repair entries'
}

test_relative_dotdot_normalization() {
	_case=$TMP_ROOT/dots
	mkdir -p "$_case/one/work/src/child" "$_case/one/dest"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/one/work/src" "$_case/one/work/src/child"

	(cd "$_case/one/work" &&
		"$WRAPPER" '../work/src/' './../dest/./moved')

	assert_has "$_case/one/dest/moved"
	assert_has "$_case/one/dest/moved/child"
	assert_lacks "$_case/one/work/src"
	assert_lacks "$_case/one/work/src/child"
	pass 'relative . and .. path components normalize before repair'
}

test_symlinked_cwd() {
	_case=$TMP_ROOT/symlink-cwd
	mkdir -p "$_case/real/project/sub/child" "$_case/dest"
	ln -s "$_case/real" "$_case/link"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/link/project" "$_case/link/project/sub" \
		"$_case/link/project/sub/child"

	(cd "$_case/link/project" && "$WRAPPER" sub "$_case/dest/moved")

	assert_has "$_case/dest/moved"
	assert_has "$_case/dest/moved/child"
	assert_lacks "$_case/link/project/sub"
	assert_lacks "$_case/link/project/sub/child"
	pass 'symlinked cwd repairs logical zoxide entries'
}

test_symlinked_cwd_mixed_entries() {
	_case=$TMP_ROOT/symlink-cwd-mixed
	mkdir -p "$_case/real/project/sub/child" "$_case/dest"
	ln -s "$_case/real" "$_case/link"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/link/project/sub" "$_case/link/project/sub/child"
	_ZO_RESOLVE_SYMLINKS=1 "$ZOXIDE" add "$_case/real/project/sub" \
		"$_case/real/project/sub/child"

	(cd "$_case/link/project" && "$WRAPPER" sub "$_case/dest/moved")

	assert_has "$_case/dest/moved"
	assert_has "$_case/dest/moved/child"
	assert_lacks "$_case/link/project/sub"
	assert_lacks "$_case/link/project/sub/child"
	assert_lacks "$_case/real/project/sub"
	assert_lacks "$_case/real/project/sub/child"
	pass 'symlinked cwd repairs both logical and physical entries'
}

test_symlinked_cwd_resolved_entries() {
	_case=$TMP_ROOT/symlink-cwd-resolved
	mkdir -p "$_case/real/project/sub/child" "$_case/real/project/dest"
	ln -s "$_case/real" "$_case/link"
	set_db "$_case/db"
	_ZO_RESOLVE_SYMLINKS=1 "$ZOXIDE" add "$_case/link/project/sub" \
		"$_case/link/project/sub/child"

	_ZO_RESOLVE_SYMLINKS=1 sh -c 'cd "$1/link/project" && shift && exec "$@"' \
		sh "$_case" "$WRAPPER" sub dest/moved

	assert_has "$_case/real/project/dest/moved"
	assert_has "$_case/real/project/dest/moved/child"
	assert_lacks "$_case/real/project/sub"
	assert_lacks "$_case/real/project/sub/child"
	pass 'symlinked cwd resolves relative destination with _ZO_RESOLVE_SYMLINKS=1'
}

test_partial_success() {
	_case=$TMP_ROOT/partial
	mkdir -p "$_case/src1/child" "$_case/src2/child" "$_case/dest"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/src1" "$_case/src1/child" \
		"$_case/src2" "$_case/src2/child"

	if "$WRAPPER" "$_case/src1" "$_case/missing" "$_case/src2" "$_case/dest" >/dev/null 2>&1; then
		fail 'partial move unexpectedly succeeded'
	fi

	assert_has "$_case/dest/src1"
	assert_has "$_case/dest/src1/child"
	assert_has "$_case/dest/src2"
	assert_has "$_case/dest/src2/child"
	assert_lacks "$_case/src1"
	assert_lacks "$_case/src2"
	assert_lacks "$_case/missing"
	pass 'partial move repairs the sources that moved'
}

test_preserves_score() {
	_case=$TMP_ROOT/score
	mkdir -p "$_case/src/child/grand" "$_case/dest"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/src" "$_case/src/child" "$_case/src/child/grand"
	"$ZOXIDE" add -s 10 "$_case/src"
	"$ZOXIDE" add -s 5 "$_case/src/child"
	"$ZOXIDE" add -s 2 "$_case/src/child/grand"

	_before_src=$(score_of "$_case/src")
	_before_child=$(score_of "$_case/src/child")
	_before_grand=$(score_of "$_case/src/child/grand")

	"$WRAPPER" "$_case/src" "$_case/dest/moved"

	assert_score_close "$_before_src" "$(score_of "$_case/dest/moved")"
	assert_score_close "$_before_child" "$(score_of "$_case/dest/moved/child")"
	assert_score_close "$_before_grand" "$(score_of "$_case/dest/moved/child/grand")"

	assert_has "$_case/dest/moved"
	assert_has "$_case/dest/moved/child"
	assert_has "$_case/dest/moved/child/grand"
	assert_lacks "$_case/src"
	pass 'move preserves per-entry zoxide scores'
}

test_glob_characters() {
	_case=$TMP_ROOT/glob
	_src="$_case/src[1]*?/child"
	mkdir -p "$_src/grand" "$_case/dest"
	set_db "$_case/db"
	"$ZOXIDE" add "$_src" "$_src/grand"

	"$WRAPPER" "$_src" "$_case/dest/moved"

	assert_has "$_case/dest/moved"
	assert_has "$_case/dest/moved/grand"
	assert_lacks "$_src"
	assert_lacks "$_src/grand"
	pass 'glob characters in paths are treated literally'
}

test_spaces_and_dash() {
	_case=$TMP_ROOT/spaces
	mkdir -p "$_case/-src dir/child" "$_case/dest dir"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/-src dir" "$_case/-src dir/child"

	"$WRAPPER" -- "$_case/-src dir" "$_case/dest dir"

	assert_has "$_case/dest dir/-src dir"
	assert_has "$_case/dest dir/-src dir/child"
	assert_lacks "$_case/-src dir"
	pass 'spaces and leading dashes in paths are preserved'
}

test_symlink_source() {
	_case=$TMP_ROOT/symlink
	mkdir -p "$_case/real/child" "$_case/dest"
	ln -s "$_case/real" "$_case/link"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/link" "$_case/link/child"

	"$WRAPPER" "$_case/link" "$_case/dest/moved"

	assert_has "$_case/dest/moved"
	assert_has "$_case/dest/moved/child"
	assert_lacks "$_case/link"
	pass 'moving a symlink to a directory repairs its entries'
}

test_absolute_symlink_alias_repair() {
	_case=$TMP_ROOT/abs-symlink
	mkdir -p "$_case/real/project/child" "$_case/dest"
	ln -s "$_case/real" "$_case/link"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/link/project" "$_case/link/project/child"
	_ZO_RESOLVE_SYMLINKS=1 "$ZOXIDE" add "$_case/real/project" \
		"$_case/real/project/child"

	"$WRAPPER" "$_case/link/project" "$_case/dest/moved"

	assert_has "$_case/dest/moved"
	assert_has "$_case/dest/moved/child"
	assert_lacks "$_case/link/project"
	assert_lacks "$_case/link/project/child"
	assert_lacks "$_case/real/project"
	assert_lacks "$_case/real/project/child"
	pass 'absolute symlink aliases repair lexical and physical entries'
}

test_relative_symlink_component_repair() {
	_case=$TMP_ROOT/relative-symlink
	mkdir -p "$_case/real/project/child" "$_case/dest"
	ln -s real "$_case/link"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/link/project" "$_case/link/project/child"
	_ZO_RESOLVE_SYMLINKS=1 "$ZOXIDE" add "$_case/real/project" \
		"$_case/real/project/child"

	(cd "$_case" && "$WRAPPER" link/project dest/moved)

	assert_has "$_case/dest/moved"
	assert_has "$_case/dest/moved/child"
	assert_lacks "$_case/link/project"
	assert_lacks "$_case/link/project/child"
	assert_lacks "$_case/real/project"
	assert_lacks "$_case/real/project/child"
	pass 'relative paths through symlinks repair lexical and physical entries'
}

test_symlink_target_directory_repair() {
	for _resolved in 0 1; do
		_case=$TMP_ROOT/symlink-dest-$_resolved
		mkdir -p "$_case/real-dest" "$_case/src/child"
		ln -s real-dest "$_case/dest"
		set_db "$_case/db"
		"$ZOXIDE" add "$_case/src" "$_case/src/child"

		if [ "$_resolved" -eq 1 ]; then
			_ZO_RESOLVE_SYMLINKS=1 "$WRAPPER" "$_case/src" "$_case/dest"
			assert_has "$_case/real-dest/src"
			assert_has "$_case/real-dest/src/child"
			assert_lacks "$_case/dest/src"
		else
			"$WRAPPER" "$_case/src" "$_case/dest"
			assert_has "$_case/dest/src"
			assert_has "$_case/dest/src/child"
			assert_lacks "$_case/real-dest/src"
		fi
		[ -d "$_case/real-dest/src/child" ] || fail 'source did not descend into symlink target'
		assert_lacks "$_case/src"
		assert_lacks "$_case/src/child"
	done
	pass 'symlinked destination directory repairs resolved and logical entries'
}

test_exchange_symlink_source_keeps_physical_entries() {
	if ! "$REAL_MV" --help 2>&1 | grep -q -e '--exchange'; then
		pass 'mv --exchange not supported; symlink exchange test skipped'
		return 0
	fi

	_case=$TMP_ROOT/exchange-symlink
	mkdir -p "$_case/real/project"
	ln -s "$_case/real" "$_case/link"
	printf 'swap\n' >"$_case/file"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/link" "$_case/real" "$_case/real/project"

	"$WRAPPER" --exchange -T "$_case/link" "$_case/file"

	assert_has "$_case/file"
	assert_has "$_case/real"
	assert_has "$_case/real/project"
	assert_lacks "$_case/link"
	pass 'exchange of a symlink does not repair its physical target entries'
}

test_exchange() {
	if ! "$REAL_MV" --help 2>&1 | grep -q -e '--exchange'; then
		pass 'mv --exchange not supported; exchange test skipped'
		return 0
	fi

	_case=$TMP_ROOT/exchange
	mkdir -p "$_case/a/child" "$_case/b/other"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/a" "$_case/a/child" "$_case/b" "$_case/b/other"

	"$WRAPPER" --exchange -T "$_case/a" "$_case/b"

	assert_has "$_case/b"
	assert_has "$_case/b/child"
	assert_has "$_case/a"
	assert_has "$_case/a/other"
	assert_lacks "$_case/a/child"
	assert_lacks "$_case/b/other"
	pass '--exchange swaps entries in both directions'
}

test_path_shadowing() {
	_case=$TMP_ROOT/shadow
	mkdir -p "$_case/bin" "$_case/src/child"
	ln -s "$WRAPPER" "$_case/bin/mv"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/src" "$_case/src/child"

	_saved_path=$PATH
	PATH=$_case/bin:$PATH
	export PATH
	mv "$_case/src" "$_case/moved"
	PATH=$_saved_path
	export PATH

	assert_has "$_case/moved"
	assert_has "$_case/moved/child"
	assert_lacks "$_case/src"
	pass 'PATH discovery skips the wrapper itself'
}

test_zoxide_remove_fallback() {
	_case=$TMP_ROOT/remove-fallback
	mkdir -p "$_case/bin" "$_case/src/child" "$_case/dest"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/src" "$_case/src/child"

	# shellcheck disable=SC2016 # literal $1, $#, and $@ belong in the fixture
	printf '#!/bin/sh\nif [ "$1" = remove ] && [ "$#" -gt 2 ]; then exit 1; fi\nexec "%s" "$@"\n' \
		"$ZOXIDE" >"$_case/bin/zoxide"
	chmod +x "$_case/bin/zoxide"

	_saved_path=$PATH
	PATH=$_case/bin:$PATH
	export PATH
	"$WRAPPER" "$_case/src" "$_case/dest/moved"
	PATH=$_saved_path
	export PATH

	assert_has "$_case/dest/moved"
	assert_has "$_case/dest/moved/child"
	assert_lacks "$_case/src"
	assert_lacks "$_case/src/child"
	pass 'failed batch removal falls back to per-entry removal'
}

test_excluded_destination_warning() {
	_case=$TMP_ROOT/exclude-warning
	mkdir -p "$_case/src/child" "$_case/dest"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/src" "$_case/src/child"

	_err=$(_ZO_EXCLUDE_DIRS="$_case/dest/moved" \
		"$WRAPPER" "$_case/src" "$_case/dest/moved" 2>&1 >/dev/null) ||
		fail 'move failed when destination was excluded from zoxide'

	[ -d "$_case/dest/moved/child" ] || fail 'directory was not moved'
	case $_err in
	*'zoxide did not record entry'*) ;;
	*) fail "expected zoxide verification warning, got: $_err" ;;
	esac
	assert_lacks "$_case/src"
	assert_has "$_case/dest/moved/child"
	pass 'excluded destination surfaces a repair warning'
}

test_database_inside_moved_tree() {
	_case=$TMP_ROOT/db-moved
	mkdir -p "$_case/tree/project/child"
	set_db "$_case/tree/db"
	"$ZOXIDE" add "$_case/tree/project" "$_case/tree/project/child"

	_err=$("$WRAPPER" "$_case/tree" "$_case/moved" 2>&1 >/dev/null) ||
		fail 'move failed when zoxide data dir was inside moved tree'

	[ -d "$_case/moved/db" ] || fail 'zoxide data dir did not move with tree'
	case $_err in
	*'skipping zoxide repairs'*) ;;
	*) fail "expected database-moved warning, got: $_err" ;;
	esac
	[ ! -e "$_case/tree" ] || fail 'old data dir path was recreated'
	pass 'moving the zoxide database tree warns and skips repairs'
}

test_bsd_option_permutation() {
	_case=$TMP_ROOT/bsd-options
	mkdir -p "$_case/src/child" "$_case/-v/grand" "$_case/dest"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/src" "$_case/src/child" \
		"$_case/-v" "$_case/-v/grand"

	_fixture=$TMP_ROOT/bsd-mv
	# shellcheck disable=SC2016 # literal $@ belongs in the fixture script
	printf '#!/bin/sh\ncase ${1:-} in\n--version) printf "mv (BSD fixture)\\n" >&2; exit 1 ;;\nesac\nexec "%s" -- "$@"\n' \
		"$REAL_MV" >"$_fixture"
	chmod +x "$_fixture"

	(cd "$_case" && MV_REAL=$_fixture "$WRAPPER" src -v dest)

	assert_has "$_case/dest/src"
	assert_has "$_case/dest/src/child"
	assert_has "$_case/dest/-v"
	assert_has "$_case/dest/-v/grand"
	assert_lacks "$_case/src"
	assert_lacks "$_case/-v"
	pass 'BSD-style option parsing treats later options as operands'
}

test_posixly_correct_option_permutation() {
	for _value in 1 ''; do
		case $_value in
		'') _label=empty ;;
		*) _label=nonempty ;;
		esac
		_case=$TMP_ROOT/posix-options-$_label
		mkdir -p "$_case/src/child" "$_case/-v/grand" "$_case/dest"
		set_db "$_case/db"
		"$ZOXIDE" add "$_case/src" "$_case/src/child" \
			"$_case/-v" "$_case/-v/grand"

		(cd "$_case" && POSIXLY_CORRECT=$_value "$WRAPPER" src -v dest)

		assert_has "$_case/dest/src"
		assert_has "$_case/dest/src/child"
		assert_has "$_case/dest/-v"
		assert_has "$_case/dest/-v/grand"
		assert_lacks "$_case/src"
		assert_lacks "$_case/-v"
	done
	pass 'POSIXLY_CORRECT disables option permutation'
}

test_gnu_option_permutation() {
	if ! "$REAL_MV" --version 2>&1 | grep -q -e 'GNU coreutils'; then
		pass 'GNU mv unavailable; GNU permutation test skipped'
		return 0
	fi

	_case=$TMP_ROOT/gnu-options
	mkdir -p "$_case/src/child"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/src" "$_case/src/child"

	(cd "$_case" && "$WRAPPER" src dest -T)

	assert_has "$_case/dest"
	assert_has "$_case/dest/child"
	assert_lacks "$_case/src"
	pass 'GNU permutes options after operands'
}

test_no_dereference_target() {
	_run_noderef_case() {
		_label=$1
		_opt=$2
		_case=$TMP_ROOT/noderef-$_label
		mkdir -p "$_case/src/child" "$_case/real-dest"
		ln -s "$_case/real-dest" "$_case/dest"
		set_db "$_case/db"
		"$ZOXIDE" add "$_case/src" "$_case/src/child"

		_fixture=$_case/mv-fixture
		# shellcheck disable=SC2016 # literal $@ belongs in the fixture script
		printf '#!/bin/sh\ncase ${1:-} in\n-h|--no-dereference)\n\tshift\n\trm -f "$2"\n\texec "%s" "$1" "$2"\n\t;;\nesac\nexec "%s" "$@"\n' \
			"$REAL_MV" "$REAL_MV" >"$_fixture"
		chmod +x "$_fixture"

		MV_REAL=$_fixture "$WRAPPER" "$_opt" "$_case/src" "$_case/dest"

		[ -d "$_case/dest" ] || fail "$_label did not replace symlink target"
		[ ! -L "$_case/dest" ] || fail "$_label left symlink target in place"
		[ ! -e "$_case/real-dest/src" ] || fail "$_label followed symlink target"
		assert_has "$_case/dest"
		assert_has "$_case/dest/child"
		assert_lacks "$_case/src"
	}
	_run_noderef_case h -h
	_run_noderef_case long --no-dereference
	pass 'no-dereference target symlink repairs rename not descent'
}

test_target_directory_case() {
	_label=$1
	_real=$2
	_opt=$3
	_case=$TMP_ROOT/$_label
	mkdir -p "$_case/src/child" "$_case/dest"
	set_db "$_case/db"
	"$ZOXIDE" add "$_case/src" "$_case/src/child"

	MV_REAL=$_real "$WRAPPER" "$_opt" "$_case/dest" "$_case/src" >/dev/null 2>&1 ||
		fail "$_label move failed"
	assert_has "$_case/dest/src"
	assert_has "$_case/dest/src/child"
	assert_lacks "$_case/src"
	pass "$_label repairs entries"
}

test_cross_implementation_options() {
	_bb=$(find_fixture_mv busybox "${MV_WRAPPER_BUSYBOX_MV:-}") || _bb=
	_tb=$(find_fixture_mv toybox "${MV_WRAPPER_TOYBOX_MV:-}") || _tb=
	if [ -z "$_bb" ] && [ -z "$_tb" ]; then
		pass 'busybox/toybox fixtures unavailable; cross-implementation tests skipped'
		return 0
	fi

	if [ -n "$_bb" ]; then
		test_target_directory_case busybox-t "$_bb" -t
		test_target_directory_case busybox-long "$_bb" --target-dir
	fi
	if [ -n "$_tb" ]; then
		test_target_directory_case toybox-t "$_tb" -t

		_case=$TMP_ROOT/toybox-exchange
		mkdir -p "$_case/a/only-a" "$_case/b/only-b"
		set_db "$_case/db"
		"$ZOXIDE" add "$_case/a" "$_case/a/only-a" \
			"$_case/b" "$_case/b/only-b"
		MV_REAL=$_tb "$WRAPPER" -x "$_case/a" "$_case/b"
		assert_has "$_case/b"
		assert_has "$_case/b/only-a"
		assert_has "$_case/a"
		assert_has "$_case/a/only-b"
		assert_lacks "$_case/a/only-a"
		assert_lacks "$_case/b/only-b"
		pass 'toybox -x swaps entries'
	fi
}

test_latency() {
	_case=$TMP_ROOT/latency
	mkdir -p "$_case"
	touch "$_case/src" "$_case/dst"

	_probe=$(date +%s%N 2>/dev/null || :)
	case $_probe in
	'' | *[!0-9]*)
		pass 'nanosecond timestamps unavailable; latency test skipped'
		return 0
		;;
	esac

	_iters=${MV_WRAPPER_BENCH_ITERS:-100}
	_max_overhead_ms=${MV_WRAPPER_MAX_OVERHEAD_MS:-20}

	_bench() {
		_b_runner=$1
		_i=0
		while [ "$_i" -lt 5 ]; do
			"$_b_runner" -n "$_case/src" "$_case/dst" >/dev/null 2>&1 || :
			_i=$((_i + 1))
		done
		_b_start=$(date +%s%N)
		_i=0
		while [ "$_i" -lt "$_iters" ]; do
			"$_b_runner" -n "$_case/src" "$_case/dst" >/dev/null 2>&1 || :
			_i=$((_i + 1))
		done
		_b_end=$(date +%s%N)
		BENCH_US=$(((_b_end - _b_start) / 1000 / _iters))
	}

	_bench "$REAL_MV"
	_real_us=$BENCH_US
	_bench "$WRAPPER"
	_wrapper_us=$BENCH_US
	_overhead_us=$((_wrapper_us - _real_us))
	[ "$_overhead_us" -ge 0 ] || _overhead_us=0

	printf 'latency: real mv %s us/op, wrapper %s us/op, overhead %s us/op (limit %s us)\n' \
		"$_real_us" "$_wrapper_us" "$_overhead_us" "$((_max_overhead_ms * 1000))"

	[ "$_overhead_us" -le $((_max_overhead_ms * 1000)) ] ||
		fail "wrapper fast-path overhead exceeds ${_max_overhead_ms}ms per call"
	pass "fast-path latency overhead is ${_overhead_us}us per call"
}

test_rename_directory
test_target_directory
test_target_directory_abbreviation
test_target_directory_forms equals
test_target_directory_forms attached
test_suffix_argument short
test_suffix_argument long
test_suffix_argument equals
test_short_option_cluster
test_no_clobber
test_no_clobber_multiple
test_multiple_sources_into_directory
test_no_target_directory
test_no_target_directory_success
test_file_move_is_transparent
test_fast_path_does_not_call_zoxide
test_no_zoxide
test_relative_paths
test_relative_dotdot_normalization
test_symlinked_cwd
test_symlinked_cwd_mixed_entries
test_symlinked_cwd_resolved_entries
test_partial_success
test_preserves_score
test_glob_characters
test_spaces_and_dash
test_symlink_source
test_absolute_symlink_alias_repair
test_relative_symlink_component_repair
test_symlink_target_directory_repair
test_exchange_symlink_source_keeps_physical_entries
test_exchange
test_path_shadowing
test_zoxide_remove_fallback
test_excluded_destination_warning
test_database_inside_moved_tree
test_bsd_option_permutation
test_posixly_correct_option_permutation
test_gnu_option_permutation
test_no_dereference_target
test_cross_implementation_options
test_latency

printf 'all tests passed\n'
