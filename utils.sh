#!/usr/bin/env bash

MODULE_TEMPLATE_DIR="module"
CWD=$(pwd)
TEMP_DIR="temp"
BIN_DIR="bin"
BUILD_DIR="build"
DL_SRCS=("direct" "archive" "apkmirror")

if [ "${GH_TOKEN-}" ]; then GH_HEADER="Authorization: token ${GH_TOKEN}"; else GH_HEADER=; fi
if [ "${GH_REPO-}" ]; then GITHUB_REPOSITORY="${GH_REPO}"; fi
NEXT_VER_CODE=${NEXT_VER_CODE:-$(date +'%Y%m%d')}
OS=$(uname -o)

toml_prep() {
	if [ ! -f "$1" ]; then return 1; fi
	if [ "${1##*.}" == toml ]; then
		__TOML__=$($TOML --output json --file "$1" .)
	elif [ "${1##*.}" == json ]; then
		__TOML__=$(cat "$1")
	else abort "config extension not supported"; fi
}
toml_get_table_names() { jq -r -e 'to_entries[] | select(.value | type == "object") | .key' <<<"$__TOML__"; }
toml_get_table_main() { jq -r -e 'to_entries | map(select(.value | type != "object")) | from_entries' <<<"$__TOML__"; }
toml_get_table() { jq -r -e ".\"${1}\"" <<<"$__TOML__"; }
toml_get() {
	local op quote_placeholder=$'\001'
	op=$(jq -r ".\"${2}\" | values" <<<"$1")
	if [ "$op" ]; then
		op="${op#"${op%%[![:space:]]*}"}"
		op="${op%"${op##*[![:space:]]}"}"
		op=${op//\\\'/$quote_placeholder}
		op=${op//"''"/$quote_placeholder}
		op=${op//"'"/'"'}
		op=${op//$quote_placeholder/$'\''}
		echo "$op"
	else return 1; fi
}

pr() { echo -e "\033[0;32m[+] ${1}\033[0m"; }
epr() {
	echo >&2 -e "\033[0;31m[-] ${1}\033[0m"
	if [ "${GITHUB_REPOSITORY-}" ]; then echo >&2 -e "::error::utils.sh [-] ${1}\n"; fi
}
wpr() {
	echo >&2 -e "\033[0;33m[!] ${1}\033[0m"
	if [ "${GITHUB_REPOSITORY-}" ]; then echo >&2 -e "::warning::utils.sh [!] ${1}\n"; fi
}

_clean_tmp() {
	rm -rf ./${TEMP_DIR}/*tmp.* ./${TEMP_DIR}/*tmp_* ./${TEMP_DIR}/*/*tmp.* ./${TEMP_DIR}/*-temporary-files ./*-temporary-files
}

abort() {
	epr "ABORT: ${1-}"
	_clean_tmp
	trap - SIGTERM SIGINT EXIT
	kill -9 -- -$$ 2>/dev/null
	exit 1
}
java() {
	if [ "${JAVA_HOME_25_X64-}" ]; then
		env -i JAVA_HOME="$JAVA_HOME_25_X64" "$JAVA_HOME_25_X64"/bin/java --enable-native-access=ALL-UNNAMED "$@"
	else
		env -i java --enable-native-access=ALL-UNNAMED "$@"
	fi
}

get_prebuilts() {
	local cli_src=$1 cli_ver=$2 patches_src=$3 patches_ver=$4
	pr "Getting prebuilts (${patches_src%/*})" >&2
	local cl_dir=${patches_src%/*}
	cl_dir=${TEMP_DIR}/${cl_dir,,}-rv
	[ -d "$cl_dir" ] || mkdir "$cl_dir"

	for src_ver in "Patches $patches_src $patches_ver" "CLI $cli_src $cli_ver"; do
		set -- $src_ver
		local tag=$1 src=$2 ver=${3-}

		local dir=${src%/*}
		dir=${TEMP_DIR}/${dir,,}-rv
		[ -d "$dir" ] || mkdir "$dir"

		local rv_rel="https://api.github.com/repos/${src}/releases" name_ver resp="" file=""
		if [ "$ver" = "dev" ]; then
			resp=$(gh_req "$rv_rel" -) || return 1
			ver=$(jq -e -r '.[] | .tag_name' <<<"$resp" | get_highest_ver) || return 1
			resp=""
		fi
		if [ "$ver" = "latest" ]; then
			# Reuse the newest cached file for 'latest' if there is one,
			# as before, instead of hitting the GitHub API on every build.
			# Only files in the format the configured CLI runs count: a
			# cached .mpp must not be picked for a Reseam build (or the
			# other way around), and the latest release may itself be a
			# dev version (e.g. anddea v5.0.0-dev.2), so dev files are
			# not skipped either.
			local cand cand_ver best_ver=""
			if [ "$tag" = "Patches" ]; then
				for cand in "$dir"/patches-*.*; do
					[ -f "$cand" ] || continue
					if [ "$cli_src" = "Reseam/reseam" ]; then
						[ "${cand##*.}" = "reseam" ] || continue
					else
						[ "${cand##*.}" != "reseam" ] || continue
					fi
					cand_ver=${cand##*/patches-}
					cand_ver=${cand_ver%.*}
					if [ -z "$best_ver" ] || [ "$(printf '%s\n%s\n' "$best_ver" "$cand_ver" | get_highest_ver)" = "$cand_ver" ]; then
						best_ver=$cand_ver
						file=$cand
					fi
				done
			elif [ "$cli_src" = "Reseam/reseam" ]; then
				for cand in "$dir"/reseam-*-linux-x64; do
					[ -f "$cand" ] || continue
					cand_ver=${cand##*/reseam-}
					cand_ver=${cand_ver%-linux-x64}
					if [ -z "$best_ver" ] || [ "$(printf '%s\n%s\n' "$best_ver" "$cand_ver" | get_highest_ver)" = "$cand_ver" ]; then
						best_ver=$cand_ver
						file=$cand
					fi
				done
			else
				for cand in "$dir"/*cli-*.jar "$dir"/*desktop-*.jar; do
					[ -f "$cand" ] || continue
					if [[ ${cand##*/} =~ -([0-9][^-]*)- ]]; then cand_ver=${BASH_REMATCH[1]}; else continue; fi
					if [ -z "$best_ver" ] || [ "$(printf '%s\n%s\n' "$best_ver" "$cand_ver" | get_highest_ver)" = "$cand_ver" ]; then
						best_ver=$cand_ver
						file=$cand
					fi
				done
			fi
			if [ -n "$file" ]; then
				ver="v${best_ver}"
			else
				resp=$(gh_req "${rv_rel}/latest" -) || return 1
				ver=$(jq -e -r '.tag_name' <<<"$resp") || return 1
			fi
		fi
		rv_rel+="/tags/${ver}"
		name_ver="$ver"

		if [ "$tag" = "CLI" ]; then
			local grab_cl="false"
			if [ -z "$file" ]; then
				file=$(find "$dir" -maxdepth 1 -type f \( -name "*cli-${name_ver#v}*.jar" -o -name "*desktop-${name_ver#v}*.jar" -o -name "reseam-${name_ver#v}-*" \) 2>/dev/null)
			fi
		elif [ "$tag" = "Patches" ]; then
			local grab_cl="true"
			if [ -z "$file" ]; then
				file=$(find "$dir" -maxdepth 1 -type f -name "*patches-${name_ver#v}.*" 2>/dev/null)
			fi
		else abort unreachable; fi

		local url tag_name matches
		file=$(grep "/[^/]*${ver#v}[^/]*\$" <<<"$file" | head -1)
		if [ -z "$file" ]; then
			local asset name
			if [ -z "$resp" ]; then resp=$(gh_req "$rv_rel" -) || return 1; fi
			tag_name=$(jq -r '.tag_name' <<<"$resp") || return 1
			matches=$(jq -e '.assets | map(select(.name | (endswith("asc") or endswith("json")) | not))' <<<"$resp") || return 1
			if [ "$tag" = "CLI" ] && [ "$(jq '[.[] | select(.name == "reseam-linux-x64")] | length' <<<"$matches")" -eq 1 ]; then
				# Reseam CLI ships a native binary per OS, not a jar.
				if [ "$OS" = "Android" ] || [ "$(uname -m)" != "x86_64" ]; then
					epr "Reseam CLI is only available for Linux x86_64, cannot build .reseam patches on this device"
					return 1
				fi
				matches=$(jq -e 'map(select(.name == "reseam-linux-x64"))' <<<"$matches")
			elif [ "$tag" = "Patches" ]; then
				# A release may ship both a Morphe (.mpp) and a Reseam
				# (.reseam) bundle; pick the one the configured CLI runs.
				local want_reseam=false
				if [ "$cli_src" = "Reseam/reseam" ]; then want_reseam=true; fi
				matches=$(jq -e --argjson want "$want_reseam" '
					(map(select(.name | endswith(".reseam")))) as $reseam
					| (map(select(.name | endswith(".reseam") | not))) as $other
					| if $want then ($reseam + $other) else ($other + $reseam) end' <<<"$matches")
			fi
			if [ "$(jq 'length' <<<"$matches")" -gt 1 ]; then
				local matches_new
				matches_new=$(jq -e -r 'map(select(.name | contains("-dev") | not))' <<<"$matches")
				if [ "$(jq 'length' <<<"$matches_new")" -eq 1 ]; then
					matches=$matches_new
				fi
			fi
			if [ "$(jq 'length' <<<"$matches")" -eq 0 ]; then
				epr "No asset was found"
				return 1
			elif [ "$(jq 'length' <<<"$matches")" -ne 1 ]; then
				wpr "More than 1 asset was found for this release. Falling back to the first one found..."
			fi
			asset=$(jq -r ".[0]" <<<"$matches")
			url=$(jq -r .url <<<"$asset")
			name=$(jq -r .name <<<"$asset")
			if [ "$tag" = "Patches" ]; then
				local name_ext="${name##*.}"
				name="patches-${tag_name#v}.${name_ext}"
			elif [ "$name" = "reseam-linux-x64" ]; then
				# The asset name carries no version; add it so the cache
				# lookup above can tell releases apart.
				name="reseam-${tag_name#v}-linux-x64"
			fi

			file="${dir}/${name}"
			gh_dl "$file" "$url" >&2 || return 1
			echo "$tag: ${src}/${name}  " >>"${cl_dir}/changelog.md"
		else
			local grab_cl="false"
			name=$(basename "$file")
			tag_name="$ver"
		fi
		if [ "$tag" = "CLI" ]; then chmod +x "$file" 2>/dev/null || :; fi

		if [ "$tag" = "Patches" ]; then
			if [ "$grab_cl" = "true" ]; then echo -e "[Changelog](https://github.com/${src}/releases/tag/${tag_name})\n" >>"${cl_dir}/changelog.md"; fi
			# .reseam bundles are signed; unpacking/repacking one to patch
			# its extension would break the signature the CLI verifies.
			if [ "$REMOVE_RV_INTEGRATIONS_CHECKS" = "true" ] && [ "${file##*.}" != "reseam" ]; then
				local extensions_ext
				extensions_ext=$(unzip -l "${file}" "extensions/shared.*" | grep -o "shared\..*") extensions_ext="${extensions_ext#*.}"
				(
					mkdir -p "${file}-zip" || return 1
					unzip -qo "${file}" -d "${file}-zip" || return 1
					java -cp "${BIN_DIR}/paccer.jar:${BIN_DIR}/dexlib2.jar" com.jhc.Main "${file}-zip/extensions/shared.${extensions_ext}" "${file}-zip/extensions/shared-patched.${extensions_ext}" || return 1
					mv -f "${file}-zip/extensions/shared-patched.${extensions_ext}" "${file}-zip/extensions/shared.${extensions_ext}" || return 1
					rm "${file}" || return 1
					cd "${file}-zip" || abort
					zip -0rq "${CWD}/${file}" . || return 1
				) >&2
				rm -r "${file}-zip" || :
			fi
		fi
		echo -n "$file "
	done
	echo
}

set_prebuilts() {
	APKSIGNER="${BIN_DIR}/apksigner.jar"
	local arch
	arch=$(uname -m)
	if [ "$arch" = aarch64 ]; then arch=arm64; elif [ "${arch:0:5}" = "armv7" ]; then arch=arm; fi
	HTMLQ="${BIN_DIR}/htmlq/htmlq-${arch}"
	AAPT2="${BIN_DIR}/aapt2/aapt2-${arch}"
	TOML="${BIN_DIR}/toml/tq-${arch}"
}

config_update() {
	if [ ! -f build.md ]; then abort "build.md not available"; fi
	declare -A sources
	: >"$TEMP_DIR"/skipped
	local upped=()
	local prcfg=false
	for table_name in $(toml_get_table_names); do
		if [ -z "$table_name" ]; then continue; fi
		t=$(toml_get_table "$table_name")
		enabled=$(toml_get "$t" enabled) || enabled=true
		if [ "$enabled" = "false" ]; then continue; fi
		PATCHES_SRC=$(toml_get "$t" patches-source) || PATCHES_SRC=$DEF_PATCHES_SRC
		PATCHES_VER=$(toml_get "$t" patches-version) || PATCHES_VER=$DEF_PATCHES_VER
		CLI_SRC=$(toml_get "$t" cli-source) || CLI_SRC=$DEF_CLI_SRC
		if [[ -v sources["$PATCHES_SRC/$PATCHES_VER/$CLI_SRC"] ]]; then
			if [ "${sources["$PATCHES_SRC/$PATCHES_VER/$CLI_SRC"]}" = 1 ]; then upped+=("$table_name"); fi
		else
			sources["$PATCHES_SRC/$PATCHES_VER/$CLI_SRC"]=0
			local rv_rel="https://api.github.com/repos/${PATCHES_SRC}/releases"
			if [ "$PATCHES_VER" = "dev" ]; then
				last_patches=$(gh_req "$rv_rel" - | jq -e -r '.[0]') || continue
			elif [ "$PATCHES_VER" = "latest" ]; then
				last_patches=$(gh_req "$rv_rel/latest" -) || continue
			else
				last_patches=$(gh_req "$rv_rel/tags/${PATCHES_VER}" -) || continue
			fi
			tag_name=$(jq -e -r '.tag_name' <<<"$last_patches") || abort "config_update error: No tag name"
			# Pick the bundle format the configured CLI runs, like
			# get_prebuilts: .reseam for the Reseam CLI, anything else
			# (e.g. .mpp) for the Morphe CLI. patches.json and signatures
			# are not bundles.
			local want_reseam=false
			if [ "$CLI_SRC" = "Reseam/reseam" ]; then want_reseam=true; fi
			if ! last_patches=$(jq -e -r --argjson want "$want_reseam" '
				[.assets[] | select(.name | (endswith("asc") or endswith("json")) | not)]
				| (map(select(.name | endswith(".reseam")))) as $reseam
				| (map(select(.name | endswith(".reseam") | not))) as $other
				| (if $want then ($reseam + $other) else ($other + $reseam) end)
				| .[0].name // empty' <<<"$last_patches"); then
				abort "config_update error: '$last_patches'"
			fi
			if [ "$last_patches" ]; then
				local name_ext="${last_patches##*.}"
				last_patches="patches-${tag_name#v}.${name_ext}"

				if ! OP=$(grep -m1 "^Patches: ${PATCHES_SRC}/${last_patches}" build.md); then
					sources["$PATCHES_SRC/$PATCHES_VER/$CLI_SRC"]=1
					prcfg=true
					upped+=("$table_name")
				else
					echo "$OP" >>"$TEMP_DIR"/skipped
				fi
			fi
		fi
	done
	if [ "$prcfg" = true ]; then
		local query=""
		for table in "${upped[@]}"; do
			if [ -n "$query" ]; then query+=" or "; fi
			query+=".key == \"$table\""
		done
		jq "to_entries | map(select(${query} or (.value | type != \"object\"))) | from_entries" <<<"$__TOML__"
	fi
}

_req() {
	local ip="$1" op="$2"
	shift 2
	local dlp="$op"
	if [ "$op" != - ]; then
		if [ -f "$op" ]; then return; fi
		dlp="$(dirname "$op")/tmp.$(basename "$op")"
		if [ -f "$dlp" ]; then
			while [ -f "$dlp" ]; do sleep 1; done
			return
		fi
	fi
	if ! curl -L -c "$TEMP_DIR/cookie.txt" -b "$TEMP_DIR/cookie.txt" --connect-timeout 10 --retry 1 --fail -s -S "$@" "$ip" -o "$dlp"; then
		epr "Request failed: $ip"
		if [ "$dlp" != - ]; then rm -f "$dlp"; fi
		return 1
	fi
	if [ "$dlp" != - ]; then
		mv -f "$dlp" "$op"
	fi
}
req() { _req "$1" "$2" -H "User-Agent: Mozilla/5.0 (X11; Linux x86_64; rv:162.0) Gecko/20100101 Firefox/162.0"; }
gh_req() { _req "$1" "$2" -H "$GH_HEADER"; }
gh_dl() {
	if [ ! -f "$1" ]; then
		pr "Getting '$1' from '$2'"
		_req "$2" "$1" -H "$GH_HEADER" -H "Accept: application/octet-stream"
	fi
}

log() { echo -e "$1  " >>"build.md"; }
record_failed() { echo "$1: $2" >>"${TEMP_DIR}/failed"; }
get_highest_ver() {
	local vers m
	vers=$(grep -v '^$' || :)
	[ -n "$vers" ] || return 0
	m=$(head -1 <<<"$vers")
	if ! semver_validate "$m"; then
		echo "$m"
	else
		# Rank stable releases above pre-releases of the same base version,
		# and sort pre-release identifiers numerically (e.g. dev.10 > dev.2).
		awk '{
			raw = $0
			v = $0
			sub(/^v/, "", v)
			dash = index(v, "-")
			if (dash > 0) {
				base = substr(v, 1, dash - 1)
				pre = substr(v, dash + 1)
				is_stable = 0
			} else {
				base = v
				pre = ""
				is_stable = 1
			}
			printf "%s\t%d\t%s\t%s\n", base, is_stable, pre, raw
		}' <<<"$vers" | sort -t$'\t' -k1,1Vr -k2,2nr -k3,3Vr | head -1 | cut -f4-
	fi
}
semver_validate() {
	local a="${1%-*}"
	local a="${a#v}"
	local ac="${a//[.0-9]/}"
	[ ${#ac} = 0 ]
}
get_patch_last_supported_ver() {
	local list_patches=$1 pkg_name=$2 inc_sel=$3 is_experimental=$4 cli_bin=${5-$cli_jar} patches_bin=${6-$patches_jar}
	# _exc_sel=$4 _exclusive=$5
	local op
	if [ "$inc_sel" ]; then
		if ! op=$(awk '{$1=$1}1' <<<"$list_patches"); then
			epr "list-patches: '$op'"
			return 1
		fi
		local ver vers="" NL=$'\n'
		while IFS= read -r line; do
			line="${line:1:${#line}-2}"
			ver=$(sed -n "/^Name: $line\$/,/^\$/p" <<<"$op" | sed -n "/^Compatible versions:\$/,/^\$/p" | tail -n +2)
			vers=${ver}${NL}
		done <<<"$(list_args "$inc_sel")"
		vers=$(awk '{$1=$1}1' <<<"$vers")
		if [ "$vers" ]; then
			get_highest_ver <<<"$vers"
			return
		fi
	fi
	op=$(patches_list_versions "$cli_bin" "$patches_bin" "$pkg_name" "$is_experimental") || return 1
	op=$(sed -n '/Most common compatible versions:/,$p' <<<"$op" | awk 'NR > 1 {print $1}')
	if [ -z "$op" ]; then
		abort "No patches found for '$pkg_name' in patches '$patches_bin'"
	elif [ "$op" = "Any" ]; then
		return
	fi
	get_highest_ver <<<"$op" || return 1
}

# -------------------- reseam --------------------
# .reseam bundles (e.g. anddea since v5) are run by the native Reseam CLI,
# not by the Morphe CLI jar. The helpers below adapt it to the same
# interfaces the Morphe path uses, so build_rv does not need a second flow.
is_reseam_bundle() { [ "${1##*.}" = "reseam" ]; }

reseam_bundle_json() {
	local cli=$1 patches=$2
	chmod +x "$cli" 2>/dev/null || :
	"$cli" bundle list "$patches" --json 2>/dev/null
}

# Public key of the bundle signer, for --trust. Listing a bundle only reads
# its signed metadata and runs none of its code.
reseam_trust_key() {
	reseam_bundle_json "$1" "$2" | jq -e -r '.bundles[0].public_key // empty'
}

# Translate Morphe/ReVanced CLI style patcher args (as used in config.toml
# and generated by build_rv) to Reseam CLI args. Reseam-native args pass
# through unchanged, so patcher-args may also be written in Reseam style.
# $2, if given, is the newline-separated list of patch names in the bundle:
# the Reseam CLI hard-fails on an unknown --enable/--disable patch, where
# the Morphe CLI only warns, so stale names in config.toml (renamed or
# removed upstream) are skipped with a warning instead of failing the build.
#   -e 'Patch' -Okey=value  ->  --enable 'Patch' --option 'Patch.key=value'
#   -d 'Patch'              ->  --disable 'Patch'
#   --exclusive             ->  --preset none
#   -f                      ->  --ignore-versions
reseam_args() {
	local -a toks=() out=()
	eval "toks=($1)"
	local known_patches=${2-} last_patch="" i tok
	for ((i = 0; i < ${#toks[@]}; i++)); do
		tok=${toks[i]}
		case "$tok" in
		-e | --enable | -d | --disable)
			last_patch=${toks[++i]-}
			if [ -n "$known_patches" ] && ! grep -Fxq "$last_patch" <<<"$known_patches"; then
				wpr "Reseam bundle has no patch '$last_patch', skipping it"
				last_patch=""
			elif [ "$tok" = "-e" ] || [ "$tok" = "--enable" ]; then
				out+=(--enable "$last_patch")
			else
				out+=(--disable "$last_patch")
			fi
			;;
		-O*)
			if [ -z "$last_patch" ]; then
				wpr "Patch option '${tok#-O}' has no preceding -e patch, skipping it for Reseam"
			else
				out+=(--option "${last_patch}.${tok#-O}")
			fi
			;;
		--exclusive) out+=(--preset none) ;;
		-f | --force) out+=(--ignore-versions) ;;
		--striplibs)
			# Reseam keeps one ABI with --abi instead of stripping the
			# rest; a list of ABIs to keep cannot be expressed, so only
			# a single ABI is translated.
			local abi=${toks[++i]-}
			case "$abi" in
			*,* | mips) wpr "--striplibs $abi cannot be expressed with Reseam --abi, keeping all ABIs" ;;
			*) out+=(--abi "$abi") ;;
			esac
			;;
		*) out+=("$tok") ;;
		esac
	done
	local quoted="" q
	for q in "${out[@]}"; do quoted+=$(printf '%q ' "$q"); done
	echo "$quoted"
}
# ------------------------------------------------

patches_list_versions() {
	local cli_jar=$1 patches_jar=$2 pkg_name=$3 is_experimental=$4
	if is_reseam_bundle "$patches_jar"; then
		local op
		if ! op=$(reseam_bundle_json "$cli_jar" "$patches_jar"); then
			epr "Could not list versions ($pkg_name) $cli_jar"
			return 1
		fi
		# Same shape as the Morphe CLI output get_patch_last_supported_ver
		# parses. Reseam bundles do not mark experimental versions, so
		# is_experimental makes no difference here.
		jq -r --arg pkg "$pkg_name" '
			"Most common compatible versions:",
			([.patches[] | select(.hidden | not)
				| .compatibility.packages[]? | select(.package == $pkg)
				| .versions[]?]
				| sort | group_by(.) | map({v: .[0], n: length})
				| sort_by(-.n) | .[].v)' <<<"$op"
		return
	fi
	local cmd_base="java -jar '$cli_jar' list-versions"

	# TODO: remove this later
	local cli_name
	cli_name=$(basename "$cli_jar")
	if [ "${cli_name::8}" = "revanced" ]; then
		cmd_base+=" -b"
	elif [ "$is_experimental" = "true" ]; then
		cmd_base+=" -x"
	fi

	local cmd="${cmd_base} --patches='$patches_jar' -f '$pkg_name'"
	if op=$(eval "$cmd" 2>&1); then
		echo "$op"
		return
	fi

	cmd="${cmd_base} '$patches_jar' -f '$pkg_name'"
	if op=$(eval "$cmd" 2>&1); then
		echo "$op"
		return
	fi

	epr "Could not list versions ($pkg_name) $cli_jar: '$op'"
	return 1
}
patches_list() {
	local cli_jar=$1 patches_jar=$2 pkg_name=$3 is_experimental=$4
	local op
	if is_reseam_bundle "$patches_jar"; then
		if ! op=$(reseam_bundle_json "$cli_jar" "$patches_jar"); then
			epr "Could not get patches list ($pkg_name) $cli_jar"
			return 1
		fi
		# Same "Name: / Compatible versions:" shape as the Morphe CLI
		# output, which is what build_rv and get_patch_last_supported_ver
		# parse. Universal patches have no version list.
		jq -r --arg pkg "$pkg_name" '
			.patches[] | select(.hidden | not)
			| select(.compatibility.kind == "universal"
				or any(.compatibility.packages[]?; .package == $pkg))
			| "Name: \(.name)",
				([.compatibility.packages[]? | select(.package == $pkg)
					| .versions[]?] as $vers
					| if ($vers | length) > 0
						then "Compatible versions:", ($vers[]), ""
						else "" end)' <<<"$op"
		return
	fi
	if ! op=$(java -jar "$cli_jar" list-patches -p "$patches_jar" --filter-package-name "$pkg_name" --versions --packages -b 2>&1); then
		local cmd="java -jar '$cli_jar' list-patches --patches '$patches_jar' -f '$pkg_name' --with-versions --with-packages"
		if [ "$is_experimental" = "true" ]; then cmd+=" -x"; fi
		if ! op=$(eval "$cmd" 2>&1); then
			epr "Could not get patches list ($pkg_name) $cli_jar: '$op'"
			return 1
		fi

	fi
	echo "$op"
}

isoneof() {
	local i=$1 v
	shift
	for v; do [ "$v" = "$i" ] && return 0; done
	return 1
}

merge_splits() {
	local bundle=$1 output=$2
	pr "Merging splits"
	if [ ! -f "$TEMP_DIR/apkeditor.jar" ]; then
		local resp dlurl
		resp=$(gh_req "https://api.github.com/repos/REAndroid/APKEditor/releases/latest" -) || return 1
		dlurl=$(jq -e -r '.assets[] | select(.name | endswith(".jar")) | .browser_download_url' <<<"$resp") || return 1
		gh_dl "$TEMP_DIR/apkeditor.jar" "$dlurl" >/dev/null || return 1
	fi
	if ! OP=$(java -jar "$TEMP_DIR/apkeditor.jar" merge -i "$bundle" -o "${output}-unsigned" -clean-meta -f 2>&1); then
		epr "APKEditor error: $OP"
		return 1
	fi
	# sign the merged stock apk
	if ! OP=$(java -jar "$APKSIGNER" sign --ks ks-p12.keystore --ks-pass pass:123456789 --key-pass pass:123456789 --ks-key-alias jhc \
		--out "${output}" "${output}-unsigned"); then
		epr "apksigner error: $OP"
		return 1
	fi
	rm "${output}.idsig" "${output}-unsigned" 2>/dev/null || :
	return 0
}

# -------------------- apkmirror --------------------
apkmirror_search() {
	local resp="$1" dpi="$2" arch="$3" apk_bundle="$4"
	local dlurl="" node app_table emptyCheck

	local apparch=('universal' 'noarch' 'arm64-v8a + armeabi-v7a')
	if [ "$arch" != "all" ]; then
		apparch+=("$arch")
	fi

	local appdpi=("nodpi" "anydpi")
	if [ "$dpi" ]; then
		appdpi+=($dpi)
	fi

	for ((n = 1; n < 40; n++)); do
		node=$($HTMLQ "div.table-row.headerFont:nth-last-child($n)" -r "span:nth-child(n+3)" <<<"$resp")
		if [ -z "$node" ]; then break; fi
		emptyCheck=$($HTMLQ -t -w "div.table-cell:nth-child(1) > a:nth-child(1)" <<<"$node" | xargs)
		if [ -z "$emptyCheck" ]; then break; fi
		app_table=$($HTMLQ --text --ignore-whitespace <<<"$node")
		if [ "$(sed -n 3p <<<"$app_table")" != "$apk_bundle" ]; then continue; fi
		dlurl=$($HTMLQ --base https://www.apkmirror.com --attribute href "div:nth-child(1) > a:nth-child(1)" <<<"$node")
		if isoneof "$(sed -n 6p <<<"$app_table")" "${appdpi[@]}" &&
			isoneof "$(sed -n 4p <<<"$app_table")" "${apparch[@]}"; then
			echo "$dlurl"
			return 0
		fi
	done
	if [ "$n" -eq 2 ] && [ "$dlurl" ]; then
		# only one apk exists, return it
		echo "$dlurl"
		return 0
	fi
	return 1
}
dl_apkmirror() {
	local url=$1 version=${2// /-} output=$3 arch=$4 dpi=$5 is_bundle=false

	if [ -f "${output}.apkm" ]; then
		merge_splits "${output}.apkm" "${output}"
		return 0
	fi

	if [ "$arch" = "arm-v7a" ]; then arch="armeabi-v7a"; fi
	local resp node app_table apkmname dlurl=""
	apkmname=$($HTMLQ "h1.marginZero" --text <<<"$__APKMIRROR_RESP__")
	apkmname="${apkmname,,}" apkmname="${apkmname// /-}" apkmname="${apkmname//[^a-z0-9-]/}"
	url="${url}/${apkmname}-${version//./-}-release/"
	resp=$(req "$url" -) || return 1
	node=$($HTMLQ "div.table-row.headerFont:nth-last-child(1)" -r "span:nth-child(n+3)" <<<"$resp")
	if [ "$node" ]; then
		for type in APK BUNDLE; do
			if dlurl=$(apkmirror_search "$resp" "$dpi" "$arch" "$type"); then
				if [ "$type" = "BUNDLE" ]; then
					is_bundle=true
				else is_bundle=false; fi
				break
			fi
		done
		if [ -z "$dlurl" ]; then return 1; fi
		resp=$(req "$dlurl" -)
	fi
	url=$(echo "$resp" | $HTMLQ --base https://www.apkmirror.com --attribute href "a.btn") || return 1
	url=$(req "$url" - | $HTMLQ --base https://www.apkmirror.com --attribute href "span > a[rel = nofollow]") || return 1

	if [ "$is_bundle" = true ]; then
		req "$url" "${output}.apkm" || return 1
		merge_splits "${output}.apkm" "${output}"
	else
		req "$url" "${output}" || return 1
	fi
}
get_apkmirror_vers() {
	local vers apkm_resp
	apkm_resp=$(req "https://www.apkmirror.com/uploads/?appcategory=${__APKMIRROR_CAT__}" -)
	vers=$(sed -n 's;.*Version:</span><span class="infoSlide-value">\(.*\) </span>.*;\1;p' <<<"$apkm_resp" | awk '{$1=$1}1')

	vers=$(grep -iv "\(beta\|alpha\)" <<<"$vers")
	local v r_vers=()
	local IFS=$'\n'
	for v in $vers; do
		grep -iq "${v} \(beta\|alpha\)" <<<"$apkm_resp" || r_vers+=("$v")
	done
	echo "${r_vers[*]}"
}
get_apkmirror_pkg_name() { sed -n 's;.*id=\(.*\)" class="accent_color.*;\1;p' <<<"$__APKMIRROR_RESP__"; }
get_apkmirror_resp() {
	__APKMIRROR_RESP__=$(req "${1}" -) || return 1
	__APKMIRROR_CAT__="${1##*/}"
}

# -------------------- uptodown --------------------
get_uptodown_resp() {
	__UPTODOWN_RESP__=$(req "${1}/versions" -) || return 1
	__UPTODOWN_RESP_PKG__=$(req "${1}/download" -) || return 1
}
get_uptodown_vers() { $HTMLQ --text ".version" <<<"$__UPTODOWN_RESP__"; }
dl_uptodown() {
	local uptodown_dlurl=$1 version=$2 output=$3 arch=$4 _dpi=$5
	if [ "$arch" = "arm-v7a" ]; then arch="armeabi-v7a"; fi

	local apparch=('arm64-v8a, armeabi-v7a, x86_64' 'arm64-v8a, armeabi-v7a, x86, x86_64' 'arm64-v8a, armeabi-v7a')
	if [ "$arch" != "all" ]; then
		apparch+=("$arch")
	fi

	local op resp data_code
	data_code=$($HTMLQ "#detail-app-name" --attribute data-code <<<"$__UPTODOWN_RESP__")
	local versionURL=""
	local is_bundle=false
	for i in {1..20}; do
		resp=$(req "${uptodown_dlurl}/apps/${data_code}/versions/${i}" -)
		if ! op=$(jq -e -r ".data | map(select(.version == \"${version}\")) | .[0]" <<<"$resp"); then
			continue
		fi
		if [ "$(jq -e -r ".kindFile" <<<"$op")" = "xapk" ]; then is_bundle=true; fi
		if versionURL=$(jq -e -r '.versionURL' <<<"$op"); then break; else return 1; fi
	done
	if [ -z "$versionURL" ]; then return 1; fi
	versionURL=$(jq -e -r '.url + "/" + .extraURL + "/" + (.versionID | tostring)' <<<"$versionURL")
	resp=$(req "$versionURL" -) || return 1

	local data_version files node_arch="" data_file_id node_class
	data_version=$($HTMLQ '.button.variants' --attribute data-version <<<"$resp") || return 1
	if [ "$data_version" ]; then
		files=$(req "${uptodown_dlurl%/*}/app/${data_code}/version/${data_version}/files" - | jq -e -r .content) || return 1
		for ((n = 1; n < 12; n += 1)); do
			node_class=$($HTMLQ -w -t ".content > :nth-child($n)" --attribute class <<<"$files") || return 1
			if [ "$node_class" != "variant" ]; then
				node_arch=$($HTMLQ -w -t ".content > :nth-child($n)" <<<"$files" | xargs) || return 1
				continue
			fi
			if [ -z "$node_arch" ]; then return 1; fi
			if ! isoneof "$node_arch" "${apparch[@]}"; then continue; fi

			file_type=$($HTMLQ -w -t ".content > :nth-child($n) > .v-file > span" <<<"$files") || return 1
			if [ "$file_type" = "xapk" ]; then is_bundle=true; else is_bundle=false; fi
			data_file_id=$($HTMLQ ".content > :nth-child($n) > .v-report" --attribute data-file-id <<<"$files") || return 1
			resp=$(req "${uptodown_dlurl}/download/${data_file_id}-x" -)
			break
		done
		if [ $n -eq 12 ]; then return 1; fi
	fi
	local data_url
	data_url=$($HTMLQ "#detail-download-button" --attribute data-url <<<"$resp") || return 1
	if [ $is_bundle = true ]; then
		req "https://dw.uptodown.com/dwn/${data_url}" "$output.apkm" || return 1
		merge_splits "${output}.apkm" "${output}"
	else
		req "https://dw.uptodown.com/dwn/${data_url}" "$output"
	fi
}
get_uptodown_pkg_name() { $HTMLQ --text "tr.full:nth-child(1) > td:nth-child(3)" <<<"$__UPTODOWN_RESP_PKG__"; }

# -------------------- archive --------------------
dl_archive() {
	local url=$1 version=${2// /} output=$3 arch=$4
	local path version_f=${version#v}

	if [ -f "${output}.apkm" ]; then
		merge_splits "${output}.apkm" "$output"
		return 0
	fi

	if ! path=$(grep -m1 "${version_f}-${arch// /}" <<<"$__ARCHIVE_RESP__"); then
		path=$(grep -m1 "${version_f}-all" <<<"$__ARCHIVE_RESP__") || return 1
	fi

	if [ "${path##*.}" = "apkm" ]; then
		req "${url}/${path}" "${output}.apkm" || return 1
		merge_splits "${output}.apkm" "$output"
	else
		req "${url}/${path}" "${output}" || return 1
	fi
}
get_archive_resp() {
	__ARCHIVE_PKG_NAME__=$(awk -F/ '{print $NF}' <<<"$1")
	local r
	r=$(req "$1" -)
	if [ -z "$r" ]; then return 1; else __ARCHIVE_RESP__=$(sed -n 's;^<a href="\(.*\)"[^"]*;\1;p' <<<"$r"); fi
}
get_archive_vers() { sed 's/^[^-]*-//;s/-\(all\|arm64-v8a\|arm-v7a\)\.\(apk\|apkm\)//g' <<<"$__ARCHIVE_RESP__"; }
get_archive_pkg_name() { echo "$__ARCHIVE_PKG_NAME__"; }

# -------------------- direct --------------------
dl_direct() {
	local url=$1 version=${2// /-} output=$3 arch=$4 _dpi=$5
	local version_f=${version#v}
	if ! grep -q "${version_f}-${arch// /}" <<<"$url"; then
		epr "Given direct-dlurl for $output is not compatible. Set proper 'arch' and 'version' options."
		return 1
	fi
	if [ "${url##*.}" = "apkm" ]; then
		req "$url" "${output}.apkm" || return 1
		merge_splits "${output}.apkm" "$output"
	else
		req "$url" "${output}" || return 1
	fi
}
get_direct_vers() { cut -d- -f2 <<<"$__DIRECT_APKNAME__"; }
get_direct_pkg_name() { cut -d- -f1 <<<"$__DIRECT_APKNAME__"; }
get_direct_resp() { __DIRECT_APKNAME__=$(awk -F/ '{print $NF}' <<<"$1"); }
# --------------------------------------------------

patch_apk() {
	local stock_input=$1 patched_apk=$2 patcher_args=$3 cli_jar=$4 patches_jar=$5 build_mode=${6-} trust_key=${7-}
	local tmp_files
	tmp_files="$(pwd)/$(mktemp -d -p "$TEMP_DIR")"

	local cmd
	if is_reseam_bundle "$patches_jar"; then
		# The Reseam CLI refuses bundles whose signer is not trusted.
		# Use the pinned patches-trust-key if configured, otherwise trust
		# the signer of the bundle that was just downloaded.
		if [ -z "$trust_key" ]; then
			trust_key=$(reseam_trust_key "$cli_jar" "$patches_jar") || trust_key=""
		fi
		if [ -z "$trust_key" ]; then
			epr "Could not read the signer key of '$patches_jar'"
			return 1
		fi
		chmod +x "$cli_jar" 2>/dev/null || :
		# The Reseam CLI only signs with ECDSA P-256 keys, so the RSA
		# ks.keystore/ks-p12.keystore used for Morphe builds cannot be
		# reused here. ks-reseam.p12 is the dedicated EC key for .reseam
		# builds; note this means they cannot update over older
		# RSA-signed builds of the same app.
		cmd="'$cli_jar' patch '$stock_input' --bundle '$patches_jar' --trust '$trust_key' \
--output '$patched_apk' --keystore ks-reseam.p12 --keystore-password 123456789"
		# Module builds are bind-mounted over the stock app, which keeps
		# its manifest; --mount leaves manifest-editing patches out.
		if [ "$build_mode" = "module" ]; then cmd+=" --mount"; fi
		local known_patches
		known_patches=$(reseam_bundle_json "$cli_jar" "$patches_jar" | jq -r '.patches[] | select(.hidden | not) | .name')
		cmd+=" $(reseam_args "$patcher_args" "$known_patches")"
	else
		cmd="java -jar '$cli_jar' patch '$stock_input' -o '$patched_apk' -p '$patches_jar' --keystore=ks.keystore \
--keystore-entry-password=123456789 --keystore-password=123456789 --signer=jhc --keystore-entry-alias=jhc -t '$tmp_files' $patcher_args"

		# TODO: remove this later
		local cli_name
		cli_name=$(basename "$cli_jar")
		if [ "${cli_name::8}" = "revanced" ]; then
			cmd+=" -b"
			if [ "$OS" = "Android" ]; then cmd+=" --custom-aapt2-binary='${AAPT2}'"; fi
		fi
	fi

	pr "$cmd"
	if eval "$cmd"; then [ -f "$patched_apk" ]; else
		rm "$patched_apk" 2>/dev/null || :
		return 1
	fi
}

check_sig() {
	local file=$1 pkg_name=$2
	local sig
	if grep -q "$pkg_name" sig.txt; then
		sig=$(java -jar "$APKSIGNER" verify --print-certs "$file" | grep ^Signer | grep SHA-256 | tail -1 | awk '{print $NF}')
		echo "$pkg_name signature: ${sig}"
		grep -qFx "$sig $pkg_name" sig.txt
	fi
}

build_rv() {
	eval "declare -A args=${1#*=}"
	local version="" pkg_name=""
	local mode_arg=${args[build_mode]} version_mode=${args[version]}
	local app_name=${args[app_name]}
	local app_name_l=${app_name,,}
	app_name_l=${app_name_l// /-}
	local table=${args[table]}
	local dl_from=${args[dl_from]}
	local arch=${args[arch]}
	local arch_f="${arch// /}"
	local is_reseam=false
	if is_reseam_bundle "${args[ptjar]}"; then is_reseam=true; fi

	local p_patcher_args=()
	if [ "${args[excluded_patches]}" ]; then p_patcher_args+=("$(join_args "${args[excluded_patches]}" -d)"); fi
	if [ "${args[included_patches]}" ]; then p_patcher_args+=("$(join_args "${args[included_patches]}" -e)"); fi
	[ "${args[exclusive_patches]}" = true ] && p_patcher_args+=("--exclusive")

	local tried_dl=()
	if [ "${args[pkg_name]}" ]; then
		pkg_name="${args[pkg_name]}"
	else
		for dl_p in "${DL_SRCS[@]}"; do
			if [ -z "${args[${dl_p}_dlurl]}" ]; then continue; fi
			if ! get_"${dl_p}"_resp "${args[${dl_p}_dlurl]}" || ! pkg_name=$(get_"${dl_p}"_pkg_name); then
				args[${dl_p}_dlurl]=""
				epr "ERROR: Could not find ${table} in ${dl_p}"
				continue
			fi
			tried_dl+=("$dl_p")
			dl_from=$dl_p
			break
		done
	fi

	if [ -z "$pkg_name" ]; then
		epr "empty pkg name, not building ${table}."
		record_failed "$table" "package name not found"
		return 0
	fi
	pr "Package name of '${table}' is '$pkg_name'"
	local list_patches

	local is_experimental="false"
	if [ "$version_mode" = "experimental" ]; then is_experimental="true"; fi
	list_patches=$(patches_list "${args[cli]}" "${args[ptjar]}" "$pkg_name" "$is_experimental") || {
		record_failed "$table" "failed to list patches"
		return 1
	}
	local get_latest_ver=false
	if isoneof "$version_mode" "auto" "experimental"; then
		if ! version=$(get_patch_last_supported_ver "$list_patches" "$pkg_name" "${args[included_patches]}" "$is_experimental" "${args[cli]}" "${args[ptjar]}"); then
			epr "get_patch_last_supported_ver failed '$list_patches'"
			record_failed "$table" "failed to resolve supported version"
			return
		elif [ -z "$version" ]; then get_latest_ver="true"; fi
	elif [ "$version_mode" = "latest" ]; then
		get_latest_ver="true"
		p_patcher_args+=("-f")
	else
		version=$version_mode
		p_patcher_args+=("-f")
	fi
	if [ $get_latest_ver = "true" ]; then
		if ! isoneof "$dl_from" "${tried_dl[@]}"; then
			if ! get_"${dl_from}"_resp "${args[${dl_from}_dlurl]}"; then
				abort "ERROR: Could not get '${table}' from '${dl_from}'"
			fi
		fi
		pkgvers=$(get_"${dl_from}"_vers)
		version=$(get_highest_ver <<<"$pkgvers") || version=$(head -1 <<<"$pkgvers")
	fi
	if [ -z "$version" ]; then
		epr "empty version, not building ${table}."
		record_failed "$table" "version not found"
		return 0
	fi

	if [ "$mode_arg" = module ]; then
		build_mode_arr=(module)
	elif [ "$mode_arg" = apk ]; then
		build_mode_arr=(apk)
	elif [ "$mode_arg" = both ]; then
		build_mode_arr=(apk module)
	fi

	pr "Choosing version '${version}' for ${table}"
	local version_f=${version// /}
	version_f=${version_f#v}
	local stock_apk="${TEMP_DIR}/${pkg_name}-${version_f}-${arch_f}.apk"
	if [ ! -f "$stock_apk" ]; then
		for dl_p in "${DL_SRCS[@]}"; do
			if [ -z "${args[${dl_p}_dlurl]}" ]; then continue; fi
			pr "Downloading '${table}' from '${dl_p}'"
			if ! isoneof "$dl_p" "${tried_dl[@]}"; then
				if ! get_"${dl_p}"_resp "${args[${dl_p}_dlurl]}"; then
					epr "ERROR: Could not get '${table}' from '${dl_p}'"
					continue
				fi
			fi
			if ! dl_"${dl_p}" "${args[${dl_p}_dlurl]}" "$version" "$stock_apk" "$arch" "${args[dpi]}" "$get_latest_ver"; then
				epr "ERROR: Could not download '${table}' from '${dl_p}' with version '${version}', arch '${arch}', dpi '${args[dpi]}'"
				continue
			fi
			break
		done
		if [ ! -f "$stock_apk" ]; then
			epr "Stock apk not found ($stock_apk)"
			record_failed "$table" "stock APK download failed"
			return 0
		fi
	fi

	local sig_op
	if [ -f "${stock_apk}.apkm" ]; then
		rm -rf "${stock_apk}-zip" || :
		unzip -j "${stock_apk}.apkm" -d "${stock_apk}-zip" >/dev/null
		local a="${stock_apk}-zip/base.apk"
		if ! sig_op=$(check_sig "$a" "$pkg_name" 2>&1); then
			epr "Not building $table, apk signature mismatch '$a': $sig_op"
			record_failed "$table" "APK signature mismatch"
			return 0
		fi
		rm -rf "${stock_apk}-zip" || :
	else
		if ! sig_op=$(check_sig "$stock_apk" "$pkg_name" 2>&1); then
			epr "Not building $table, apk signature mismatch '$stock_apk': $sig_op"
			record_failed "$table" "APK signature mismatch"
			return 0
		fi
	fi
	log "${table}: ${version}"
	if [ "${args[patcher_args]}" ]; then p_patcher_args+=("${args[patcher_args]}"); fi

	local branding_patch
	branding_patch=$(grep "^Name: " <<<"$list_patches" | grep -i "custom branding" || :) branding_patch=${branding_patch#*: }
	if [[ ${p_patcher_args[*]} =~ $branding_patch ]]; then
		branding_patch=""
	fi

	local microg_patch
	microg_patch=$(grep "^Name: " <<<"$list_patches" | grep -i "gmscore\|microg" || :) microg_patch=${microg_patch#*: }
	if [ -n "$microg_patch" ] && [[ ${p_patcher_args[*]} =~ $microg_patch ]]; then
		wpr "Cannot include/exclude microg patch as that's done by rvmm builder automatically."
		p_patcher_args=("${p_patcher_args[@]//-[ei] ${microg_patch}/}")
	fi

	local patcher_args patched_apk build_mode
	local rv_brand_f=${args[rv_brand],,}
	rv_brand_f=${rv_brand_f// /-}
	for build_mode in "${build_mode_arr[@]}"; do
		patcher_args=("${p_patcher_args[@]}")
		pr "Building '${table}' in '$build_mode' mode"
		patched_apk="${TEMP_DIR}/${app_name_l}-${rv_brand_f}-${version_f}-${arch_f}-${build_mode}.apk"

		if [ "$build_mode" = "apk" ]; then
			if [ -n "$microg_patch" ]; then
				patcher_args+=("-e \"${microg_patch}\"")
			fi
		elif [ "$build_mode" = "module" ]; then
			if [ -n "$microg_patch" ]; then
				patcher_args+=("-d \"${microg_patch}\"")
			fi
			if [ -n "$branding_patch" ]; then
				patcher_args+=("-d \"${branding_patch}\"")
			fi
		else
			abort unreachable
		fi

		if [ "${args[enable_update_checks]}" = "true" ] && [ "$is_reseam" = true ]; then
			wpr "enable-update-checks is a Morphe (.mpp) patch and cannot be used with a .reseam bundle, skipping it"
		fi
		if [ "${args[enable_update_checks]}" = "true" ] && [ "$is_reseam" = false ] && [ "$build_mode" = "apk" ] &&
			[ -n "${GITHUB_REPOSITORY-}" ] && [ -n "${NEXT_VER_CODE-}" ]; then
			local p="$TEMP_DIR/jhc-update-check.mpp"
			if [ ! -f $p ]; then
				local resp dlurl
				resp=$(gh_req "https://api.github.com/repos/j-hc/morphe-jhc-update-check-patch/releases/latest" -) || return 1
				dlurl=$(jq -e -r '.assets[0] | .browser_download_url' <<<"$resp") || return 1
				gh_dl $p "$dlurl" >/dev/null || return 1
			fi
			patcher_args+=("-p '$p'")
			patcher_args+=("-e 'j-hc Update Check'")
			patcher_args+=("-e 'j-hc Update Check Res' -OcurrentTag='\"${NEXT_VER_CODE}\"' -OupdateRepo='\"${GITHUB_REPOSITORY}\"'")
		fi

		if [ "$is_reseam" = true ]; then
			# Reseam equivalent of --striplibs: --abi keeps only the
			# native libraries for that ABI. For a universal ('all')
			# build there is no single ABI to keep, so keep them all.
			if [ "$arch" = "arm64-v8a" ]; then
				patcher_args+=("--abi arm64-v8a")
			elif [ "$arch" = "arm-v7a" ]; then
				patcher_args+=("--abi armeabi-v7a")
			elif [ "$arch" = "x86" ] || [ "$arch" = "x86_64" ]; then
				patcher_args+=("--abi $arch")
			fi
		elif grep -Fq -- '--striplibs' <<<"$(java 2>&1 -jar "$cli_jar" patch)"; then
			# bug in --striplibs ?
			if [ "$build_mode" = "module" ]; then
				patcher_args+=("--striplibs mips")
			else
				if [ "$arch" = "arm64-v8a" ]; then
					patcher_args+=("--striplibs arm64-v8a")
				elif [ "$arch" = "arm-v7a" ]; then
					patcher_args+=("--striplibs armeabi-v7a")
				elif [ "$arch" = "x86" ]; then
					patcher_args+=("--striplibs x86")
				elif [ "$arch" = "x86_64" ]; then
					patcher_args+=("--striplibs x86_64")
				else
					patcher_args+=("--striplibs arm64-v8a,armeabi-v7a")
				fi
			fi
		fi

		local apk_output="${BUILD_DIR}/${app_name_l}-${rv_brand_f}-v${version_f}-${arch_f}.apk"
		if [ "${NORB:-}" != true ] || { [ ! -f "$patched_apk" ] && [ ! -f "$apk_output" ]; }; then
			if ! patch_apk "$stock_apk" "$patched_apk" "${patcher_args[*]}" "${args[cli]}" "${args[ptjar]}" "$build_mode" "${args[trust_key]-}"; then
				epr "Building '${table}' failed!"
				record_failed "$table ($build_mode)" "patch failed"
				return 0
			fi
		fi
		if [ "$build_mode" = apk ]; then
			if [ "${NORB:-}" != true ] || { [ ! -f "$patched_apk" ] && [ ! -f "$apk_output" ]; }; then
				mv -f "$patched_apk" "$apk_output"
			else
				cp -f "$patched_apk" "$apk_output"
			fi
			pr "Built ${table} (non-root): '${apk_output}'"
			continue
		fi
		local base_template
		base_template=$(mktemp -d -p "$TEMP_DIR")
		cp -a $MODULE_TEMPLATE_DIR/. "$base_template"
		local upj="${table,,}-update.json"

		module_config "$base_template" "$pkg_name" "$version" "$arch"

		local patches_ver="${patches_jar##*/}"
		patches_ver="${patches_ver#patches-}"
		patches_ver="${patches_ver%.*}"
		module_prop \
			"${args[module_prop_name]}" \
			"${app_name} ${args[rv_brand]}" \
			"${version} (patches ${patches_ver})" \
			"${app_name} ${args[rv_brand]} module" \
			"https://raw.githubusercontent.com/${GITHUB_REPOSITORY-}/update/${upj}" \
			"$base_template"

		local module_output="${app_name_l}-${rv_brand_f}-module-v${version_f}-${arch_f}.zip"
		pr "Packing module ${table}"
		cp -f "$patched_apk" "${base_template}/base.apk"

		if [ "${args[include_stock]}" != "disable" ]; then
			mkdir -p "${base_template}/stock/"
			if [ "${args[include_stock]}" = "merged" ]; then
				cp -f "$stock_apk" "${base_template}/stock/base.apk"
			elif [ "${args[include_stock]}" = "split" ]; then
				if [ ! -f "${stock_apk}.apkm" ]; then
					epr "Cannot include as 'split' because stock apk of $table_name is not a bundle"
					return 0
				fi
				if [ "$arch" = "arm64-v8a" ]; then
					unzip -j "${stock_apk}.apkm" '*.apk' -x '*x86_64.apk' -x '*x86.apk' -x '*armeabi_v7a.apk' -d "${base_template}/stock/" >/dev/null 2>&1
				elif [ "$arch" = "arm-v7a" ]; then
					unzip -j "${stock_apk}.apkm" '*.apk' -x '*x86_64.apk' -x '*x86.apk' -x '*arm64_v8a.apk' -d "${base_template}/stock/" >/dev/null 2>&1
				elif [ "$arch" = "x86" ]; then
					unzip -j "${stock_apk}.apkm" '*.apk' -x '*x86_64.apk' -x '*arm64_v8a.apk' -x '*armeabi_v7a.apk' -d "${base_template}/stock/" >/dev/null 2>&1
				elif [ "$arch" = "x86_64" ]; then
					unzip -j "${stock_apk}.apkm" '*.apk' -x '*x86.apk' -x '*arm64_v8a.apk' -x '*armeabi_v7a.apk' -d "${base_template}/stock/" >/dev/null 2>&1
				else
					unzip -j "${stock_apk}.apkm" '*.apk' -x '*x86_64.apk' -x '*x86.apk' -d "${base_template}/stock/" >/dev/null 2>&1
				fi
			fi
		fi

		pushd >/dev/null "$base_template" || abort "Module template dir not found"
		zip -"$COMPRESSION_LEVEL" -FSqr "${CWD}/${BUILD_DIR}/${module_output}" .
		popd >/dev/null || :
		pr "Built ${table} (root): '${BUILD_DIR}/${module_output}'"
	done
}

list_args() { tr -d '\t\r' <<<"$1" | tr -s ' ' | sed 's/" "/"\n"/g' | sed 's/\([^"]\)"\([^"]\)/\1'\''\2/g' | grep -v '^$' || :; }
join_args() { list_args "$1" | sed "s/^/${2} /" | paste -sd " " - || :; }

module_config() {
	local ma=""
	if [ "$4" = "arm64-v8a" ]; then
		ma="arm64"
	elif [ "$4" = "arm-v7a" ]; then
		ma="arm"
	fi
	echo "PKG_NAME=$2
PKG_VER=$3
MODULE_ARCH=$ma" >"$1/config"
}
module_prop() {
	echo "id=${1}
name=${2}
version=${3}
versionCode=${NEXT_VER_CODE}
author=peternmuller
description=${4}" >"${6}/module.prop"

	if [ "$ENABLE_MODULE_UPDATE" = true ]; then echo "updateJson=${5}" >>"${6}/module.prop"; fi
}
