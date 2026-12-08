#!/bin/bash
# SSH Server - Unsafe Configuration [Lin]
# TechCollective custom monitor. Alerts when the SSH server accepts unsafe
# authentication or weak or legacy cryptography, or a user's authorized_keys
# holds a weak key.
#
# Reads the effective configuration from `sshd -T`, which resolves Include and
# sshd_config.d drop-ins. Match blocks are found by reading the configuration
# files, and evaluated with `sshd -T -C` for root and for one non-root user.
#
# Input variables:
#   usrAllowPasswordAuth  true = password authentication is not a finding (default false)
#   usrMinRsaBits         RSA host and authorized keys below this are weak, 1024-16384 (default 2048)
#   usrRequirePqKex       true = no post-quantum key exchange is a finding, not an info line (default false)
#   usrIgnoreChecks       comma-separated check IDs to skip (default empty)
#
# Read-only: it never edits sshd_config, restarts sshd or touches a key.
# Exit 0 healthy or no SSH server, 1 alert or could not check.

set -u
export LC_ALL=C
# The agent's PATH can be short; test shims earlier on it still win.
PATH="${PATH:-}:/usr/local/sbin:/usr/sbin:/sbin:/usr/local/bin:/usr/bin:/bin"

strAllIds="PERMIT_ROOT_PASSWORD PASSWORD_AUTH EMPTY_PASSWORDS MATCH_OVERRIDE WEAK_KEX WEAK_CIPHER WEAK_MAC SHA1_SIGNATURES WEAK_HOSTKEY NO_PQ_KEX WEAK_AUTHORIZED_KEY"
strTestAddr="203.0.113.1"   # a documentation address: no real client connects from it

blnResultEmitted=0

emit_result() {
	local msg="${1//$'\n'/ }"
	printf '%s\n' '<-Start Result->' "STATUS=${msg}" '<-End Result->'
	blnResultEmitted=1
}

# One result block on every path, and never healthy, if the script dies first.
on_exit() {
	local code=$?
	if [ "$blnResultEmitted" -eq 0 ]; then
		# On a signal $? is 0 and bash exits with the signal's code whatever this says.
		local why="shell exit ${code}"
		[ "$code" -eq 0 ] && why="stopped by a signal"
		printf '%s\n' '<-Start Result->' "STATUS=Check failed before it could decide (${why}); see the component's raw job output for the error" '<-End Result->'
		exit 1
	fi
	exit "$code"
}
trap on_exit EXIT

have() { command -v "$1" >/dev/null 2>&1; }
guard() { if have timeout; then timeout 20 "$@"; else "$@"; fi; }
refuse() { emit_result "Check could not run: $1"; exit 1; }

#------------------------------------------------------------ input validation

usrAllowPasswordAuth="${usrAllowPasswordAuth:-false}"
usrRequirePqKex="${usrRequirePqKex:-false}"
for strName in usrAllowPasswordAuth usrRequirePqKex; do
	strVal="${!strName}"
	strVal="${strVal//[[:space:]]/}"
	strVal="${strVal,,}"
	case "$strVal" in
		true | false) printf -v "$strName" '%s' "$strVal" ;;
		*) refuse "${strName} must be true or false (given: '${strVal}')" ;;
	esac
done

usrMinRsaBits="${usrMinRsaBits:-2048}"
usrMinRsaBits="${usrMinRsaBits//[[:space:]]/}"
case "$usrMinRsaBits" in
	'' | *[!0-9]*) refuse "usrMinRsaBits must be a whole number 1024-16384 (given: '${usrMinRsaBits}')" ;;
esac
if [ "${#usrMinRsaBits}" -gt 5 ] || [ "$usrMinRsaBits" -lt 1024 ] || [ "$usrMinRsaBits" -gt 16384 ]; then
	refuse "usrMinRsaBits must be between 1024 and 16384 (given: ${usrMinRsaBits})"
fi

usrIgnoreChecks="${usrIgnoreChecks:-}"
usrIgnoreChecks="${usrIgnoreChecks//[[:space:]]/}"
usrIgnoreChecks="${usrIgnoreChecks^^}"
strIgnore=""
while IFS= read -r -d , strId; do
	[ -n "$strId" ] || continue
	case " $strAllIds " in
		*" $strId "*) strIgnore="${strIgnore:+$strIgnore, }$strId" ;;
		*) refuse "usrIgnoreChecks names an unknown check '${strId}'; the checks are: ${strAllIds// /, }" ;;
	esac
done <<<"${usrIgnoreChecks},"
strIgnoredNote="${strIgnore:+ (ignored: $strIgnore)}"

#------------------------------------------------------------ findings

strIds="" strFindings="" strInfo=""

ignored() { case ", $strIgnore," in *", $1,"*) return 0 ;; esac; return 1; }

add_finding() {
	ignored "$1" && return 0
	case " $strIds " in *" $1 "*) ;; *) strIds="${strIds:+$strIds }$1" ;; esac
	strFindings+="$1: $2"$'\n'
}

info() { strInfo+="INFO $1"$'\n'; }

# cfgval CONFIG KEYWORD: the keyword's value in `sshd -T` output.
cfgval() { awk -v k="$2" '$1 == k { sub(/^[^ ]+ ?/, ""); print; exit }' <<<"$1"; }

# matching LIST PATTERN...: the entries of a comma-separated list that match a glob.
matching() {
	local a p out="" IFS=,
	for a in $1; do
		for p in "${@:2}"; do
			# shellcheck disable=SC2254  # the patterns are globs, matched as globs on purpose
			case "$a" in $p) out+="${out:+ }$a"; break ;; esac
		done
	done
	printf '%s' "$out"
}

# auth_findings CONFIG: one "ID|evidence" line per unsafe authentication setting.
auth_findings() {
	local k
	[ "$(cfgval "$1" permitrootlogin)" = yes ] && echo "PERMIT_ROOT_PASSWORD|PermitRootLogin yes"
	if [ "$usrAllowPasswordAuth" != true ]; then
		[ "$(cfgval "$1" passwordauthentication)" = yes ] && echo "PASSWORD_AUTH|PasswordAuthentication yes"
		if [ "$(cfgval "$1" usepam)" = yes ]; then
			# OpenSSH before 8.7 prints only the older name.
			for k in kbdinteractiveauthentication challengeresponseauthentication; do
				[ "$(cfgval "$1" "$k")" = yes ] && echo "PASSWORD_AUTH|${k} yes with UsePAM yes"
			done
		fi
	fi
	[ "$(cfgval "$1" permitemptypasswords)" = yes ] && echo "EMPTY_PASSWORDS|PermitEmptyPasswords yes"
	return 0
}

# match_overrides: "Match criteria|keyword value" for each of the three keywords
# set inside a Match block. sshd -T cannot list Match blocks, so this reads the
# files: sshd_config, then every file an Include names.
# shortcut: an Include written inside a Match block is read as a file of its own,
# and the main file is taken to be /etc/ssh/sshd_config; follow sshd's own parse if either bites.
match_overrides() {
	local -a files=(/etc/ssh/sshd_config)
	local i=0 f line kw val m g p
	while [ "$i" -lt "${#files[@]}" ] && [ "$i" -lt 200 ]; do
		f="${files[$i]}"; i=$((i + 1)); m=""
		[ -f "$f" ] && [ -r "$f" ] || continue
		while IFS= read -r line || [ -n "$line" ]; do
			line="${line#"${line%%[![:space:]]*}"}"
			kw="${line%%[[:space:]=]*}"
			val="${line#"$kw"}"
			val="${val#"${val%%[![:space:]=]*}"}"
			val="${val%"${val##*[![:space:]]}"}"
			kw="${kw,,}"
			case "$kw" in
				include)
					# shellcheck disable=SC2086  # Include takes several patterns, split on spaces
					for g in $val; do
						[[ $g = /* ]] || g="/etc/ssh/$g"
						# shellcheck disable=SC2086  # the pattern is a glob and must expand
						for p in $g; do files+=("$p"); done
					done ;;
				match)
					# "Match all" is the global configuration again, which sshd -T already shows.
					if [ "${val,,}" = all ]; then m=""; else m="Match $val"; fi ;;
				passwordauthentication | permitrootlogin | authenticationmethods)
					[ -n "$m" ] && printf '%s|%s %s\n' "$m" "$kw" "${val,,}" ;;
			esac
		done <"$f"
	done
}

# keyinfo FILE: "bits|TYPE|comment" for each key ssh-keygen reads in it. Never key material.
keyinfo() {
	guard ssh-keygen -lf "$1" 2>/dev/null | awk '{
		t = $NF; gsub(/[()]/, "", t)
		c = ""; for (i = 3; i < NF; i++) c = c (c == "" ? "" : " ") $i
		gsub(/[^[:print:]]/, "", c)
		if ($1 ~ /^[0-9]+$/) print $1 "|" t "|" substr(c, 1, 40)
	}'
}

weak_key() {
	case "$2" in
		DSA*) return 0 ;;
		RSA*) [ "$1" -lt "$usrMinRsaBits" ] && return 0 ;;
	esac
	return 1
}

#------------------------------------------------------------ is there an SSH server

have sshd || { emit_result "No SSH server: sshd is not installed"; exit 0; }

ssh_server_on() {
	local u
	have pgrep && pgrep -x sshd >/dev/null 2>&1 && return 0
	have systemctl || return 1
	for u in ssh.service sshd.service ssh.socket sshd.socket; do
		guard systemctl -q is-active "$u" 2>/dev/null && return 0
		guard systemctl -q is-enabled "$u" 2>/dev/null && return 0
	done
	return 1
}
ssh_server_on || { emit_result "No SSH server: sshd is installed but not enabled or running"; exit 0; }

have awk || refuse "awk not found in PATH"
have ssh-keygen || refuse "ssh-keygen not found in PATH"

if ! strBase="$(guard sshd -T 2>&1)"; then
	emit_result "Check could not run: sshd -T failed, so the SSH server configuration is invalid or unreadable: $(printf '%s\n' "$strBase" | awk 'NF { print; exit }')"
	printf '%s\n' '<-Start Diagnostic->' "$strBase" '<-End Diagnostic->'
	exit 1
fi

#------------------------------------------------------------ AUTH

strBaseAuth="$(auth_findings "$strBase")"
while IFS='|' read -r strId strEv; do
	[ -n "$strId" ] && add_finding "$strId" "$strEv"
done <<<"$strBaseAuth"

#------------------------------------------------------------ Match blocks

strBaseMethods="$(cfgval "$strBase" authenticationmethods)"
strMatchSeen=""

while IFS='|' read -r strMatch strKv; do
	[ -n "$strMatch" ] || continue
	blnBad=0 strNote=""
	case "$strKv" in
		"passwordauthentication yes") [ "$usrAllowPasswordAuth" = true ] || ignored PASSWORD_AUTH || blnBad=1 ;;
		"permitrootlogin yes") ignored PERMIT_ROOT_PASSWORD || blnBad=1 ;;
		"authenticationmethods "*)
			# "any" is the loosest setting, so a Match can only tighten it.
			[ "$strBaseMethods" = any ] || [ "${strKv#* }" = "$strBaseMethods" ] || blnBad=1
			strNote=" (global: ${strBaseMethods})" ;;
	esac
	if [ "$blnBad" -eq 1 ]; then
		add_finding MATCH_OVERRIDE "${strMatch} sets ${strKv}${strNote}"
		strMatchSeen+="|${strKv}|"
	fi
done <<<"$(match_overrides)"

# What sshd itself applies to root and to one ordinary user. This catches
# overrides the file read above does not look for or cannot see.
strPasswd="$(guard getent passwd 2>/dev/null)" || strPasswd="$(cat /etc/passwd 2>/dev/null)"
strUser="$(awk -F: '$3 >= 1000 && $3 < 65000 { print $1; exit }' <<<"$strPasswd")"
for strSpec in root "${strUser:-tc-nonroot}"; do
	strWho="root"; [ "$strSpec" = root ] || strWho="a non-root user"
	if ! strCfg="$(guard sshd -T -C "user=${strSpec},host=x,addr=${strTestAddr}" 2>/dev/null)"; then
		info "Match blocks could not be evaluated for ${strWho} (sshd -T -C failed)"
		continue
	fi
	strMethods="$(cfgval "$strCfg" authenticationmethods)"
	strCfgAuth="$(auth_findings "$strCfg")"
	if [ "$strBaseMethods" != any ] && [ "$strMethods" != "$strBaseMethods" ]; then
		strCfgAuth+=$'\n'"MATCH_OVERRIDE|AuthenticationMethods ${strMethods} (global: ${strBaseMethods})"
	fi
	while IFS='|' read -r strId strEv; do
		[ -n "$strId" ] || continue
		ignored "$strId" && continue
		case $'\n'"$strBaseAuth"$'\n' in *$'\n'"${strId}|${strEv}"$'\n'*) continue ;; esac
		strKey="${strEv%% (global*}"; strKey="${strKey,,}"
		case "$strMatchSeen" in *"|${strKey}|"*) continue ;; esac
		add_finding MATCH_OVERRIDE "for ${strWho} from ${strTestAddr}, a Match block sets ${strEv}"
		strMatchSeen+="|${strKey}|"
	done <<<"$strCfgAuth"
done

#------------------------------------------------------------ CRYPTO

# check_list ID KEYWORD PATTERN...: a finding if the keyword's algorithm list holds a match.
check_list() {
	local w
	w="$(matching "$(cfgval "$strBase" "$2")" "${@:3}")"
	[ -n "$w" ] && add_finding "$1" "$2 offers $w"
	return 0
}

# *-sha1 covers diffie-hellman-group1-sha1, -group14-sha1 and -group-exchange-sha1.
check_list WEAK_KEX kexalgorithms '*-sha1'
check_list WEAK_CIPHER ciphers '*-cbc' '*-cbc@*' '3des-*' 'arcfour*' 'blowfish-*' 'cast128-*'
check_list WEAK_MAC macs 'hmac-md5*' 'hmac-sha1*' 'umac-64*' '*-96'
# pubkeyacceptedkeytypes is the name before OpenSSH 8.5.
for strKw in hostkeyalgorithms pubkeyacceptedalgorithms pubkeyacceptedkeytypes; do
	check_list SHA1_SIGNATURES "$strKw" ssh-rsa ssh-dss 'ssh-rsa-cert-v01@*' 'ssh-dss-cert-v01@*'
done

while read -r strKw strPath; do
	[ "$strKw" = hostkey ] || continue
	IFS='|' read -r strBits strType _ <<<"$(keyinfo "$strPath")"
	[ -n "$strBits" ] && weak_key "$strBits" "$strType" && add_finding WEAK_HOSTKEY "${strType} host key ${strPath} is ${strBits} bits"
done <<<"$strBase"

arrPq=(mlkem768x25519-sha256 sntrup761x25519-sha512 'sntrup761x25519-sha512@openssh.com')
strPqInfo=""
if [ -z "$(matching "$(cfgval "$strBase" kexalgorithms)" "${arrPq[@]}")" ]; then
	# ssh comes from the same OpenSSH build, and sshd has no -Q of its own.
	if ! have ssh; then
		strWhy="cannot tell whether this OpenSSH supports one (no ssh client to ask)"
	elif [ -n "$(matching "$(guard ssh -Q kex 2>/dev/null | tr '\n' ',')" "${arrPq[@]}")" ]; then
		strWhy="this OpenSSH supports one, but KexAlgorithms leaves it out"
	else
		strWhy="this OpenSSH is too old to support one"
	fi
	if [ "$usrRequirePqKex" = true ]; then
		add_finding NO_PQ_KEX "no post-quantum key exchange offered; ${strWhy}"
	elif ! ignored NO_PQ_KEX; then
		strPqInfo="NO_PQ_KEX: no post-quantum key exchange offered; ${strWhy}"
	fi
fi

#------------------------------------------------------------ KEYS

strKeyFiles="$(cfgval "$strBase" authorizedkeysfile)"
declare -A arrSeenFile=()
intWeak=0 strCounts="" strScanNote=""
while IFS=: read -r strUser _ _ _ _ strHome _; do
	[ -n "$strHome" ] || continue
	# Homes on a slow or dead network mount must not eat the component timeout.
	if [ "$SECONDS" -gt 45 ]; then
		strScanNote="authorized key scan stopped after 45 seconds; not every user was checked"
		break
	fi
	[ -d "$strHome" ] || continue
	intKeys=0
	# shellcheck disable=SC2086  # AuthorizedKeysFile is a space-separated list of paths
	for strPat in .ssh/authorized_keys .ssh/authorized_keys2 $strKeyFiles; do
		[ "$strPat" = none ] && continue
		strFile="${strPat//%h/$strHome}"
		strFile="${strFile//%u/$strUser}"
		strFile="${strFile//%%/%}"
		[[ $strFile = /* ]] || strFile="${strHome}/${strFile}"
		[ -n "${arrSeenFile[$strFile]:-}" ] && continue
		arrSeenFile[$strFile]=1
		[ -f "$strFile" ] || continue
		while IFS='|' read -r strBits strType strComment; do
			[ -n "$strBits" ] || continue
			intKeys=$((intKeys + 1))
			weak_key "$strBits" "$strType" || continue
			intWeak=$((intWeak + 1))
			[ "$intWeak" -le 10 ] && add_finding WEAK_AUTHORIZED_KEY "user ${strUser}: ${strType} ${strBits} bits, comment '${strComment}'"
		done <<<"$(keyinfo "$strFile")"
	done
	[ "$intKeys" -gt 0 ] && strCounts+="${strCounts:+, }${strUser} ${intKeys}"
done <<<"$strPasswd"
[ "$intWeak" -gt 10 ] && add_finding WEAK_AUTHORIZED_KEY "and $((intWeak - 10)) more weak keys"

#------------------------------------------------------------ INFO and the result

info "OpenSSH version: $(sshd -V 2>&1 | awk 'match($0, /OpenSSH_[^ ,]*/) { print substr($0, RSTART, RLENGTH); exit }')"
info "X11Forwarding: $(cfgval "$strBase" x11forwarding)"
info "MaxAuthTries: $(cfgval "$strBase" maxauthtries)"
info "authorized keys per user: ${strCounts:-none}"
info "configured port(s): $(awk '$1 == "port" { printf "%s%s", s, $2; s = ", " }' <<<"$strBase")"
[ -n "$strPqInfo" ] && info "$strPqInfo"
[ -n "$strScanNote" ] && info "$strScanNote"

if [ -z "$strIds" ]; then
	emit_result "0 findings: no unsafe SSH server setting found${strIgnoredNote}"
	printf '%s' "$strInfo"
	exit 0
fi

# shellcheck disable=SC2086  # split the space-separated IDs to count them
set -- $strIds
strNoun="findings"; [ "$#" -eq 1 ] && strNoun="finding"
emit_result "$# ${strNoun}: ${strIds// /, }${strIgnoredNote}"
printf '%s\n' '<-Start Diagnostic->'
printf '%s%s' "$strFindings" "$strInfo"
printf '%s\n' '<-End Diagnostic->'
exit 1
