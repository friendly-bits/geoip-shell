#!/bin/sh
# shellcheck disable=SC2154,SC1090,SC2034,SC2086,SC2015,SC2016

# geoip-shell-fetch.sh

# Copyright: antonk (antonk.d3v@gmail.com)
# github.com/friendly-bits

#### Initial setup
p_name="geoip-shell"
GS_ID=fetch
script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)

geoinit="${p_name}-geoinit.sh"
for geoinit_path in "$script_dir/$geoinit" "/usr/bin/$geoinit"; do
	[ -f "$geoinit_path" ] && break
done

. "$geoinit_path" &&
source_lib arrays "$script_dir/lib" "$LIB_DIR" || die

san_args "$@"
newifs "$delim"
set -- $_args
oldifs


#### USAGE

usage() {
cat <<EOF

Usage: $me -t <"country"|"asn"> -l <"list_ids"> -p <path> [-s <path>] [-u <"source">] [-f] [-d] [-V] [-h]

1) Fetches IP lists for given country codes from either: RIPE API, ipdeny, MaxMind, IPinfo, IP2Location
	(supports any combination of ipv4 and ipv6 lists)

2) Parses, validates the downloaded lists, and saves each one to a separate file.

Options:
  -t <"country"|"asn">    $sp8: Type: "country" or "asn"
  -l <"list_ids"> $sp16: $list_ids_usage
  -p <path>       $sp16: Path to directory where downloaded and compiled IP lists will be stored.
  -s <path>       $sp16: Path to a file to register fetch results in.
  -u <ripe|ipdeny|maxmind|ipinfo|ip2location> : Specify IP list source.
 
  -r : Raw mode (outputs newline-delimited lists rather than nftables-ready ones)
  -f : Force using fetched lists even if list timestamp didn't change compared to existing list
  -d : Debug
  -V : Version
  -h : This help

EOF
}


#### Parse args

while getopts ":t:l:p:o:s:u:rfdVh" opt; do
	case $opt in
		t) src_type=$OPTARG ;;
		l) lists_arg=$OPTARG ;;
		p) iplist_dir_f=$OPTARG ;;
		s) FETCH_RES_FILE=$OPTARG ;;
		u) src_arg=$OPTARG ;;

		r) raw_mode=1 ;;
		f) force_update=1 ;;
		d) debugmode_arg=1 ;;
		V) echo "$curr_ver"; exit 0 ;;
		h) usage; exit 0 ;;
		*) unknownopt
	esac
done
shift $((OPTIND-1))
extra_args "$@"

setdebug

debugentermsg


#### FUNCTIONS

die_f() { rm -rf "$FETCH_TMP_DIR"; die "$@"; }

# converts yyyymmdd to yyyy-mm-dd
# 1 - raw date
# 2 - var name for output
date_raw_to_compat() {
	[ -z "$1" ] && { unset "$2"; return 1; }
	mon_temp="${1#????}"
	eval "$2"='${1%????}-${mon_temp%??}-${1#??????}'
}

reg_server_date() {
	case "$1" in
		[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9])
			set_a_arr_el server_dates_arr "$2=$1"
			debugprint "Got date from $3 for '$2': '$1'."
			;;
		*)
			debugprint "$FAIL get date from $3 for '$2'."
			:
	esac
}

# get list time based on the file date on the server
get_src_dates_ipdeny() {
	tmp_file_path="${FETCH_TMP_DIR}/${p_name}_ipdeny"

	_res=
	for list_id in $valid_lists; do
		f="${list_id#*_}"; case "$_res" in *"$f"*) ;; *) _res="$_res$f "; esac
	done
	gsd_families="${_res% }"

	for family in $gsd_families; do
		case "$family" in
			ipv4) server_url="$ipdeny_ipv4_url" ;;
			ipv6) server_url="$ipdeny_ipv6_url"
		esac
		debugprint "getting listing from url '$server_url'..."

		server_html_file="${tmp_file_path}_dl_page_${family}.tmp"
		server_plaintext_file="${tmp_file_path}_plaintext_${family}.tmp"
		# debugprint "timestamp fetch command: '$fetch_cmd_date \"https://${server_url}\" > \"$server_html_file\""
		$fetch_cmd_date "https://$server_url" > "$server_html_file"

		debugprint "Processing $family listing on the IPDENY server..."

		# 1st part of awk strips HTML tags, 2nd part trims extra spaces
		[ -f "$server_html_file" ] && $awk_cmd '{gsub("<[^>]*>", "")} {$1=$1};1' "$server_html_file" > "$server_plaintext_file" ||
			echolog "failed to fetch server dates from the IPDENY server."
		rm -f "$server_html_file"
	done

	for list_id in $valid_lists; do
		curr_l_name="${list_id%%_*}"
		family="${list_id#*_}"
		server_plaintext_file="${tmp_file_path}_plaintext_${family}.tmp"
		# picks the line for the correct entry, then picks the 2nd field which is the date
		# matches that to date in format 'dd-Mon-20yy', then converts to 'yyyymmdd'
		[ -f "$server_plaintext_file" ] && server_date="$(
			$awk_cmd -v c="$curr_l_name" '($1==tolower(c)"-aggregated.zone" && $2 ~ /^[0-3][0-9]-...-20[1-9][0-9]$/) {split($2,d,"-");
				date=sprintf("%04d%02d%02d", d[3],index("  JanFebMarAprMayJunJulAugSepOctNovDec",d[2])/3,d[1]); print date}' \
				"$server_plaintext_file"
		)"

		reg_server_date "$server_date" "$list_id" IPDENY
	done

	for family in $gsd_families; do rm -f "${tmp_file_path}_plaintext_${family}.tmp"; done
}

# get list time based on the filename on the server
get_src_dates_ripe() {
	server_html_file="${FETCH_TMP_DIR}/geoip-shell_server_dl_page.tmp"

	[ ! "$ripe_url_stats" ] && { echolog -err "get_src_dates_ripe(): \$ripe_url_stats variable should not be empty!"; return 1; }

	for registry in $registries; do
		tolower reg_lc "$registry"
		server_url="$ripe_url_stats/$reg_lc"

		debugprint "getting listing from url '$server_url'..."

		# debugprint "timestamp fetch command: '$fetch_cmd_date \"https://${server_url}\" > \"$server_html_file\""
		$fetch_cmd_date "https://$server_url" > "$server_html_file"

		debugprint "Processing the listing..."
		# gets a listing and filters it by something like '-xxxxxxxx.md5' where x's are numbers,
		# then cuts out everything but the numbers, sorts and gets the latest one
		# based on a heuristic but it's a standard format and unlikely to change
		server_date="$(grep -oE '\-[0-9]{8}\.md5' < "$server_html_file" | cut -b 2-9 | sort -V | tail -n1)"

		rm -f "$server_html_file"
		get_a_arr_val fetch_lists_arr "$registry" list_ids
		for list_id in $list_ids; do
			reg_server_date "$server_date" "$list_id" RIPE
		done
	done
}

get_last_modified() {
	sed -n "/[Ll]ast-[Mm]odified:.*,/{
		s/\r//g;
		s/.*[Ll]ast-[Mm]odified${blank}*:${blank}*//;
		s/^[A-Z][a-z][a-z],${blanks}//;
		s/${blanks}GMT${blank}*//;
		s/${blanks}[0-9][0-9]:[0-9][0-9]:[0-9][0-9]$//;
		p;q;}" |
		# matches input to date in format 'dd Mon 20yy', then converts to 'yyyymmdd'
		awk '
			BEGIN{rv=1}
			$0 ~ /^[0-3][0-9] ... 20[1-9][0-9]$/ {
				split($0,d," ");
				date=sprintf("%04d%02d%02d",d[3],index("  JanFebMarAprMayJunJulAugSepOctNovDec",d[2])/3,d[1])
				print date
				rv=0
				exit
			}
			END{exit rv}
		'
}

# get list time based on Last Modified string in HTTP response
get_src_dates_maxmind() {
	server_url="https://${maxmind_url}/${mm_db_name}-Country-CSV/download?suffix=zip"

	debugprint "getting date from url '$server_url'..."

	case "$fetch_cmd" in
		curl*) fetch_cmd_date="$fetch_cmd_date --head" ;;
		wget*) fetch_cmd_date="$fetch_cmd_date -S --method HEAD"
	esac

	debugprint "timestamp fetch command: $fetch_cmd_date \"${server_url}\""

	maxmind_db_date="$(
		$fetch_cmd_date "$server_url" 2>&1 |
		get_last_modified
	)" && [ -n "${maxmind_db_date}" ] || return 1

	for list_id in $valid_lists; do
		reg_server_date "$maxmind_db_date" "$list_id" MAXMIND
	done
	:
}

# get list time based on the "Database Last Updated" line in the header of the downloaded list
get_src_dates_ip2location() {
	for list_id in $valid_lists; do
		curr_l_name_lc="${list_id%%_*}"; tolower curr_l_name_lc
		family="${list_id#*_}"
		server_url="https://${ip2location_url}/${family}/country/cidr/${curr_l_name_lc}"

		debugprint "getting date from url '$server_url'..."

		# keep the downloaded list so that process_l_name() doesn't have to fetch it again
		fetched_file="${FETCH_TMP_DIR}/${p_name}_fetched-${list_id}.tmp"
		$fetch_cmd_date "$server_url" > "$fetched_file"

		server_date="$(
			sed -n '/^# Database Last Updated:/{s/^# Database Last Updated:[[:blank:]]*//;s/-//g;p;q;}' "$fetched_file"
		)"
		unset fetched_file

		reg_server_date "$server_date" "$list_id" IP2LOCATION
	done
	:
}

# get list time based on Last Modified string in HTTP response
get_src_dates_ipinfo() {
	server_url="https://${ipinfo_url}/ipinfo_${ipinfo_db_name}.csv.gz?token=${ipinfo_token}"

	debugprint "getting date from $server_url..."

	case "$fetch_cmd" in
		curl*) fetch_cmd_date="$fetch_cmd_date --head" ;;
		wget*) fetch_cmd_date="$fetch_cmd_date -S --method HEAD"
	esac

	debugprint "timestamp fetch command: $fetch_cmd_date \"${server_url}\""

	ipinfo_db_date="$(
		$fetch_cmd_date "$server_url" 2>&1 |
		get_last_modified
	)" && [ -n "${ipinfo_db_date}" ] || return 1

	for list_id in $valid_lists; do
		reg_server_date "$ipinfo_db_date" "$list_id" IPINFO
	done
	:
}

parse_ip2location_country() {
	in_file="$1" out_file="$2"
	grep -v '^#' "$in_file" | grep '[^[:blank:]]' > "$out_file" && [ -s "$out_file" ] &&
		return 0
	return 1
}

parse_ripe_country() {
	in_file="$1" out_file="$2" family_parse="$3"
	tr ',' '\n' < "$in_file" |
		sed -n "/\"${family_parse}\":\[/{s/.*\[//;:1 /]/{s/].*//;p;q;};p;n;b1;}" |
		grep "^[^\"]*\"[^\"][^\"]*\"[^\"]*$" |
		cut -d \" -f2 > "$out_file" && [ -s "$out_file" ] &&
			return 0
	return 1
}

preparse_maxmind_csv() {
	in_file="$1" out_file="$2" l_names_parse="$3" family_parse="$4" db_name_parse="$5"
	mm_countries_tmp_file="$FETCH_TMP_DIR/maxmind_countries.csv"
	san_str l_names_parse_regex "$l_names_parse" " " "|"

	unzip -p "$in_file" "*/${db_name_parse}-Country-Locations-en.csv" > "$mm_countries_tmp_file" || {
		rm -f "$mm_countries_tmp_file"
		return 1
	}

	unzip -p "$in_file"  "*/${db_name_parse}-Country-Blocks-IPv${family_parse#ipv}.csv" |
		$awk_cmd -F ',' "
			NR==FNR { if (\$5~/^($l_names_parse_regex)$/) {l_names[\$1]=\$5}; next}
			\$2 in l_names {print l_names[\$2] \" \" \$1}
		" "$mm_countries_tmp_file" - | gzip -c > "$out_file" &&
			[ -s "$out_file" ] && {
				rm -f "$mm_countries_tmp_file"
				return 0
			}
	rm -f "$mm_countries_tmp_file"
	return 1
}

preparse_ipinfo_csv() {
	in_file="$1" out_file="$2" l_names_parse="$3" family_parse="$4" db_name_parse="$5"
	preparse_regex=
	case "$family" in
		ipv4) preparse_regex="${blank}[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*" ;;
		ipv6) preparse_regex="${blank}[0-9a-fA-F]*:[0-9a-fA-F]*"
	esac

	gzip -cd "$in_file" |
		sed 's/"[^"]*"//' | # ipinfo has entries with commas enclosed in double-quotes
		$awk_cmd -F ',' -v c="$l_names_parse" '
			BEGIN{split(c,c_arr," "); for (k in c_arr) {l_name=c_arr[k]; if (l_name) l_names[l_name]} }
			$3 in l_names {print $3 " " $1}
		' |
		grep "$preparse_regex" |
		gzip -c > "$out_file" &&
			[ -s "$out_file" ] && return 0
	return 1
}

parse_ipinfo_maxmind_db() {
	in_file="$1" out_file="$2" l_name_parse="$3"

	gzip -cd "$in_file" |
		sed -n "/^$l_name_parse/{s/^$l_name_parse${blanks}//;p;}" > "$out_file" &&
		[ -s "$out_file" ] &&
			return 0
	return 1
}

# populates $registries, "fetch_lists_arr" array)
group_lists_by_registry() {
	registries=
	# group lists by registry
	for registry in $VALID_REGISTRIES; do
		list_ids=
		eval "registry_l_names=\"\${${registry}}\""

		case "$registry_l_names" in
			''|*[!\ A-Z]*) die_f "Failed to load cca2.list or it has unexpected data."
		esac

		for list_id in $valid_lists; do
			l_name="${list_id%_*}"
			is_included "$l_name" "$registry_l_names" && {
				add2list list_ids "$list_id"
			}
		done
		[ -n "$list_ids" ] || continue

		registries="${registries}${registries:+ }${registry}"
		set_a_arr_el fetch_lists_arr "$registry=$list_ids"
	done

	failed_lists="$valid_lists"
}

# checks vars retrieved from the status file
# and populates variables $prev_list_reg, $prev_date_raw, $prev_date_compat, $prev_s_cnt
check_prev_list() {
	list_id="$1"
	unset prev_list_reg prev_date_raw prev_date_compat prev_s_cnt

	eval "prev_s_cnt=\"\$prev_ips_cnt_${list_id}_${dl_src}\""
	case "$prev_s_cnt" in
		''|0) prev_s_cnt=''
			debugprint "Previous IP ranges count for '$list_id' is 0."
			;;
		*)
			eval "prev_date_compat=\"\$prev_date_${list_id}_${dl_src}\""
			if [ "$prev_date_compat" ]; then
				prev_list_reg=true
				p="$prev_date_compat"
				mon_temp="${p#?????}"
				prev_date_raw="${p%??????}${mon_temp%???}${p#????????}"
			else
				debugprint "Note: status file '$status_file' has no information for list '$purple$list_id$n_c' from $dl_src."
				prev_s_cnt=
			fi
	esac
}

# checks whether any of the IP lists need update
# and populates $up_to_date_lists, $l_names_need_update accordingly
check_updates() {
	time_now="$(date +%s)"

	if [ "$src_type" = country ]; then
		printf '\n%s\n' "Checking for IP list updates on the $dl_src_cap server..."

		case "$dl_src" in
			ipdeny) get_src_dates_ipdeny ;;
			ripe) get_src_dates_ripe ;;
			maxmind) get_src_dates_maxmind ;;
			ipinfo) get_src_dates_ipinfo ;;
			ip2location) get_src_dates_ip2location ;;
			*) die_f "Unexpected country IP list source: '$dl_src'."
		esac
	else
		:
	fi

	unset up_to_date_lists l_names_need_update families no_date_lists
	for list_id in $valid_lists; do
		get_a_arr_val server_dates_arr "$list_id" src_date_raw
		date_raw_to_compat "$src_date_raw" src_date_compat

		if [ ! "$src_date_compat" ]; then
			add2list no_date_lists "$list_id"
			src_date_raw="$(date +%Y%m%d)"; force_update=1
			date_raw_to_compat "$src_date_raw" src_date_compat
		fi

		src_time="$(date -d "$src_date_compat" +%s)"

		time_diff=$(( time_now - src_time ))

		# warn the user if the date on the server is older than now by more than a week
		# (5 weeks for ip2location, since the "Database Last Updated" date of its CIDR export
		# can lag behind the twice-monthly database updates)
		stale_limit=604800
		[ "$dl_src" = ip2location ] && stale_limit=3024000
		if [ "$time_diff" -gt "$stale_limit" ]; then
			msg1="Newest IP list for '$list_id' on the $dl_src_cap server is dated '$src_date_compat' which is more than $((stale_limit / 86400)) days old."
			msg2="Either your clock is incorrect, or $dl_src_cap is not updating the list for '$list_id'."
			msg3="If it's the latter, please notify the developer."
			echolog -warn "$msg1" "$msg2" "$msg3"
		fi

		check_prev_list "$list_id"

		if [ "$prev_list_reg" ] && [ "$src_date_raw" -le "$prev_date_raw" ] && [ ! "$force_update" ] && [ "$MANMODE" != 1 ]; then
			add2list up_to_date_lists "$list_id"
		else
			add2list l_names_need_update "${list_id%_*}"
			add2list families "${list_id##*_}"
		fi
	done

	[ "$no_date_lists" ] &&
		echolog -warn "$FAIL get the timestamp from the server for IP lists: '$no_date_lists'. Will try to fetch anyway."
	[ "$up_to_date_lists" ] &&
		echolog "IP lists '${purple}$up_to_date_lists${n_c}' are already ${green}up-to-date${n_c} with the $dl_src_cap server."
	:
}

rm_tmp_f() {
	rm -f "$fetched_file" "$parsed_list" "$valid_list"
	set +f
	rm -f "$FETCH_TMP_DIR/${p_name}_preparsed"*.tmp
	set -f
}

list_failed() {
	rm_tmp_f
	[ "$1" ] && echolog -err "$1"
}

# 1 - fetch cmd
# 2 - url
# 3 - output file
fetch_file() {
	[ $# = 3 ] || { bad_args fetch_file "$@"; return 1; }

	debugprint "fetch command: $1 \"$2\" > \"$3\""
	$1 "$2" > "$3" || {
		fetch_rv=$?
		err_cmd="$(printf %s "$1" | sed 's/--user=[^ ]*/--user=<redacted>/;s/--password=[^ ]*/--password=<redacted>/')"
		echolog -err "${fetch_cmd%% *} returned error code $fetch_rv for command:" "$err_cmd \"$2\""
		return 1
	}
	[ -s "$3" ] || return 1

	printf '%s\n' "Fetch successful."
	:
}


fetch_ipinfo_maxmind() {
	case "$dl_src" in
		maxmind)
			db_name="$mm_db_name"
			db_ext=zip
			dl_url="${maxmind_url}/${mm_db_name}-Country-CSV/download?suffix=zip"
			src_fname=mm ;;
		ipinfo)
			db_name="$ipinfo_db_name"
			db_ext=gz
			dl_url="${ipinfo_url}/ipinfo_${ipinfo_db_name}.csv.gz?token=${ipinfo_token}"
			src_fname=ipinfo ;;
	esac
	eval "db_date=\"\${${dl_src}_db_date}\""
	fetched_db_path="${GEORUN_DIR}/${p_name}_fetched-${src_fname}-db_${db_date}.${db_ext}"

	if [ "$keep_fetched_db" = true ] && [ -s "$fetched_db_path" ]; then
		printf '%s\n' "Using previously fetched database from ${dl_src_cap}..."
	else
		set +f; rm -f "${GEORUN_DIR}/${p_name}_fetched-${src_fname}-db"*; set -f
		printf '%s\n' "Fetching the database from ${dl_src_cap}..."

		fetch_file "$fetch_cmd" "https://$dl_url" "$fetched_db_path" || {
			list_failed "$FAIL fetch the database from ${dl_src_cap}"
			rm -f "$fetched_db_path"
			return 1
		}
	fi

	printf '\n%s' "Pre-parsing the database... "
	for family in $families; do
		preparsed_db="$FETCH_TMP_DIR/${p_name}_preparsed_${dl_src}-${family}.gz.tmp"
		case "$dl_src" in
			maxmind) preparse_cmd=preparse_maxmind_csv ;;
			ipinfo) preparse_cmd=preparse_ipinfo_csv ;;
		esac
		$preparse_cmd "$fetched_db_path" "$preparsed_db" "$l_names_need_update" "$family" "$db_name" || {
			FAIL
			rm -f "$fetched_db_path" "$preparsed_db"
			echolog -err "$FAIL pre-parse the database from ${dl_src_cap}."
			return 1
		}
	done
	OK

	[ "$keep_fetched_db" = true ] || rm -f "$fetched_db_path"

	for family in $families; do
		preparsed_db="$FETCH_TMP_DIR/${p_name}_preparsed_${dl_src}-${family}.gz.tmp"
		for l_name in $l_names_need_update; do
			list_id="${l_name}_${family}"
			is_included "$list_id" "$excl_lists" && continue
			parsed_list="$FETCH_TMP_DIR/${p_name}_fetched-${list_id}.tmp"
			printf %s "Parsing IP list '${purple}$list_id${n_c}':  "

			parse_ipinfo_maxmind_db "$preparsed_db" "$parsed_list" "$l_name" || {
				rm -f "$preparsed_db" "$parsed_list"
				echolog -err "$FAIL parse the IP list for '$list_id'."
				return 1
			}
			OK
		done
		rm -f "$preparsed_db"
	done
	echo

	:
}

process_l_name() {
	curr_l_name="$1"
	tolower curr_l_name_lc "$curr_l_name"
	debugprint "Processing list name: '$l_name'"
	unset list_path fetched_file
	fetched_path_prefix="${FETCH_TMP_DIR:?}/${p_name}_fetched-"
	for family in $families; do
		list_id="${curr_l_name}_${family}"
		is_included "$list_id" "$excl_lists" && continue

		rm_fetched_list_id=
		case "$dl_src" in
			ripe)
				fetched_file="${fetched_path_prefix}${curr_l_name}.tmp"
				dl_url="${ripe_url_api}v4_format=prefix&resource=${curr_l_name}" ;;
			maxmind|ipinfo)
				fetched_file="${fetched_path_prefix}${list_id}.tmp"
				rm_fetched_list_id=1
				dl_url="" ;;
			ip2location)
				fetched_file="${fetched_path_prefix}${list_id}.tmp"
				rm_fetched_list_id=1
				dl_url="${ip2location_url}/${family}/country/cidr/${curr_l_name_lc}" ;;
			ipdeny)
				fetched_file="${fetched_path_prefix}${list_id}.tmp"
				rm_fetched_list_id=1
				case "$family" in
					ipv4) dl_url="${ipdeny_ipv4_url}/${curr_l_name_lc}-aggregated.zone" ;;
					*) dl_url="${ipdeny_ipv6_url}/${curr_l_name_lc}-aggregated.zone"
				esac ;;
			*) die_f "Unsupported source: '$dl_src'."
		esac

		list_path="${iplist_dir_f:?}/$list_id.iplist"

		parsed_list="$FETCH_TMP_DIR/${p_name}_parsed-${list_id}.tmp"

		valid_s_cnt=0
		failed_s_cnt=0

		if [ ! -s "$fetched_file" ]; then
			case "$dl_src" in
				ripe) fetch_subj="IP list for country '${purple}$curr_l_name${n_c}'" ;;
				maxmind|ipinfo) list_failed "Fetched file '$fetched_file' for list ID '$list_id' not found"; return 1 ;;
				ipdeny|ip2location) fetch_subj="IP list for '${purple}$list_id${n_c}'"
			esac
			printf '\n%s\n' "Fetching the $fetch_subj from $dl_src_cap..."

			fetch_file "$fetch_cmd" "https://$dl_url" "$fetched_file" || {
				list_failed "$FAIL fetch the $fetch_subj from $dl_src_cap."
				return 1
			}
		fi

		[ -s "$fetched_file" ] || { list_failed "$FAIL fetch the $fetch_subj from $dl_src_cap."; continue; }

		case "$dl_src" in
			ip2location)
				printf %s "Parsing IP list '${purple}$list_id${n_c}':  "
				parse_ip2location_country "$fetched_file" "$parsed_list" ||
					{ list_failed "$FAIL parse the IP list for '$list_id'."; continue; }
				OK ;;
			ripe)
				printf %s "Parsing IP list '${purple}$list_id${n_c}':  "
				parse_ripe_country "$fetched_file" "$parsed_list" "$family" ||
					{ list_failed "$FAIL parse the IP list for '$list_id'."; continue; }
				OK ;;
			maxmind|ipinfo|ipdeny) mv "$fetched_file" "$parsed_list"
		esac

		# Validate the parsed list, populate the $valid_s_cnt, $failed_s_cnt
		printf_s "Validating '$purple$list_id$n_c'... "
		valid_list="$FETCH_TMP_DIR/validated-${list_id}.tmp"

		case "${dl_src}" in
			ipinfo)
				case "$family" in
					ipv4) addr_regex="$ip_or_range_regex_ipv4" ;;
					ipv6) addr_regex="$ip_or_range_regex_ipv6"
				esac ;;
			ip2location)
				# some valid ipv6 prefixes here are written with 8 colons (e.g. 2a01:4f8:cfff:3:1:63:1::/112),
				# which the default ipv6 regex rejects
				case "$family" in
					ipv4) addr_regex="$range_regex_ipv4" ;;
					ipv6) addr_regex="${ipv6_regex_ip2location}/$maskbits_regex_ipv6"
				esac ;;
			*)
				case "$family" in
					ipv4) addr_regex="$range_regex_ipv4" ;;
					ipv6) addr_regex="$range_regex_ipv6"
				esac ;;
		esac
		grep -E "^$addr_regex$" "$parsed_list" > "$valid_list"

		parsed_s_cnt=$(wc -w < "$parsed_list")
		valid_s_cnt=$(wc -w < "$valid_list")
		failed_s_cnt=$(( parsed_s_cnt - valid_s_cnt ))

		if [ "$failed_s_cnt" != 0 ]; then
			failed_s="$(grep -Ev  "$addr_regex" "$parsed_list")"

			list_failed "${_nl}out of $parsed_s_cnt entries in IP list '${purple}$list_id${n_c}', $failed_s_cnt entries ${red}failed validation${n_c}."
			if [ $failed_s_cnt -gt 10 ]; then
					echo "First 10 failed entries:"
					printf '%s\n' "$failed_s" | head -n10
					printf '\n'
			else
				printf '%s\n%s\n\n' "Following entries failed validation:" "$failed_s"
			fi
			rm -f "$parsed_list"
			continue
		else
			rm -f "$parsed_list"
			printf '%s\n' "${green}OK${n_c} (IP ranges: $valid_s_cnt)"
		fi

		check_entries_cnt_drop "$list_id" || { list_failed; continue; }

		debugprint "Updating $list_path... "
		if [ "$raw_mode" ]; then
			cat "$valid_list"
		else
			printf %s "elements={ "
			tr '\n' ',' < "$valid_list"
			printf '%s\n' "}"
		fi > "$list_path" || { list_failed "$FAIL write to file '$list_path'"; continue; }

		touch -d "$src_date_compat" "$list_path"
		add2list fetched_lists "$list_id"
		set_a_arr_el entries_cnt_arr "$list_id=$valid_s_cnt"
		set_a_arr_el list_date_arr "$list_id=$src_date_compat"

		rm -f "$valid_list"
		[ "$rm_fetched_list_id" ] && rm -f "$fetched_file"
	done

	rm -f "$fetched_file"
	:
}

# Get cmd's and opts for best available DL utility
get_fetch_util() {
	gfu_src="$6" gfu_src_cap="$7"
	gfu_main_timeout=16
	case "$gfu_src" in
		ipdeny|maxmind|ipinfo|ipinfo_app|ip2location) gfu_main_timeout=16 ;;
		ripe) gfu_main_timeout=22 # ripe api may be slow at processing initial request for a non-ripe region
	esac

	wget_con_check_ptrn="HTTP/.* (403|301|302) "
	ucl_con_check_ptrn="HTTP error (301|302|403)($| )"
	curl_con_check_ptrn="(301|302|403)($| )"

	ucl_cmd="uclient-fetch -O -"
	curl_cmd="curl -f --retry 2"
	wget_cmd="wget -O -"

	unset gfu_cmd_main gfu_cmd_date gfu_cmd_q gfu_cmd_con_check gfu_con_check_ptrn

	for util in curl wget uclient-fetch; do
		[ -z "${GS_FORCE_FETCH_UTIL}" ] || [ "${util}" = "${GS_FORCE_FETCH_UTIL}" ] || continue
		checkutil "$util" || continue
		unset ssl_util
		util_path="$(readlink -f "$(command -v "$util")")"
		[ "${util_path##*/}" = "uclient-fetch" ] && util="uclient-fetch"

		# source-specific fetch opts
		unset auth_opts auth_opts_wget auth_opts_curl
		case "$gfu_src" in
			maxmind)
				forced_utils="wget curl"
				auth_opts_wget=" --user=${mm_acc_id} --password=${mm_license_key}"
				auth_opts_curl=" -u $mm_acc_id:$mm_license_key" ;;
		esac
		[ -n "$forced_utils" ] && {
			san_str forced_utils_pr "$forced_utils" " " " or "
			is_included "$util" "$forced_utils" || die "Can not fetch from $gfu_src_cap with $util. Please install $forced_utils_pr."
		}
		eval "auth_opts=\"\${auth_opts_${util}}\""

		# cmds and opts
		if [ "$util" = "uclient-fetch" ]; then
			gfu_cmd_con_check="$ucl_cmd -T 7 -s"
			gfu_cmd_date="$ucl_cmd -T 16 -q"
			gfu_cmd_q="$ucl_cmd -T $gfu_main_timeout -q"
			gfu_cmd_main="$ucl_cmd -T $gfu_main_timeout"
			gfu_con_check_ptrn="$ucl_con_check_ptrn"
			{ [ -s /usr/bin/ssl_client ] || [ -s /usr/lib/libustream-ssl.so ] || [ -s /lib/libustream-ssl.so ]; } &&
				ssl_util=1
		else
			case "$util" in
				curl)
					curl --help curl 2>/dev/null | grep '\--fail-early' 1>/dev/null &&
						curl_cmd="${curl_cmd} --fail-early"
					unset curl_con_check_extra curl_main_extra
					curl --help connection 2>/dev/null | $awk_cmd '
						/--speed-limit/ {l=1; next}
						/--speed-time/ {t=1; next}
						END{if (l && t) exit 0; exit 1}
					' &&
					{
						curl_con_check_extra=" --speed-limit 512 --speed-time 15"
						curl_main_extra=" --speed-limit 4096 --speed-time 15"
					}
					gfu_cmd_con_check="${curl_cmd}${curl_con_check_extra} -o /dev/null --write-out '%{http_code}' --connect-timeout 7 -s --head"
					gfu_cmd_main="${curl_cmd}${auth_opts}${curl_main_extra} -L -f --connect-timeout ${gfu_main_timeout}"
					gfu_cmd_date="${curl_cmd}${auth_opts}${curl_con_check_extra} -L -f --connect-timeout 16 -s -S"
					gfu_cmd_q="${gfu_cmd_main} -s -S"
					gfu_cmd_main="${gfu_cmd_main} --progress-bar"
					gfu_con_check_ptrn="${curl_con_check_ptrn}"
					curl --version 2>/dev/null | grep -E "Protocols:.*${blank}https(${blank}|$)" 1>/dev/null &&
						ssl_util=1 ;;
				wget)
					unset wget_tries wget_show_progress wget_max_redirect wget_con_check_max_redirect wget_server_response

					wget_ver="$(wget --version 2>/dev/null | head -n6)"
					case "$wget_ver" in
						*"GNU Wget"*)
							wget_server_response=" --server-response"
							wget_show_progress=" --show-progress"
							wget_max_redirect=" --max-redirect=10"
							wget_con_check_max_redirect=" --max-redirect=0"
							wget_tries=" --tries=2"
							gfu_con_check_ptrn="$wget_con_check_ptrn" ;;
						*)
							echolog -warn "Unknown wget version is installed. Fetching with it may or may not work. Install curl or GNU wget to remove this warning."
							gfu_con_check_ptrn="(${ucl_con_check_ptrn}|${wget_con_check_ptrn})"
					esac

					gfu_cmd_con_check="${wget_cmd}${wget_server_response}${wget_con_check_max_redirect}${wget_tries} --timeout=7 --spider"
					gfu_cmd_main="${wget_cmd}${wget_max_redirect}${wget_tries}${auth_opts} -q"
					gfu_cmd_date="${gfu_cmd_main} --timeout=16"
					gfu_cmd_main="${gfu_cmd_main} --timeout=${gfu_main_timeout}"
					gfu_cmd_q="${gfu_cmd_main}"
					gfu_cmd_main="${gfu_cmd_main}${wget_show_progress}"
					case "$wget_ver" in *"+https"*)
						ssl_util=1
					esac ;;
			esac
		fi

		[ -n "$ssl_util" ] && break
	done

	[ -n "$gfu_cmd_main" ] || die "Compatible download utilites (curl/wget/uclient-fetch) unavailable."

	if [ -z "$ssl_util" ] ||
		{
			[ -n "$_OWRTFW" ] && ! { [ -s /etc/ssl/certs/ca-certificates.crt ] && [ -s /etc/ssl/cert.pem ]; }
		}; then
		echolog -warn "SSL support is required for download but SSL support was not detected. Fetch may fail."
		[ -n "$_OWRTFW" ] && echolog "Please install the package 'ca-bundle' and one of the packages: libustream-mbedtls, libustream-openssl, libustream-wolfssl."
	fi

	eval "$1"='$gfu_cmd_main' "$2"='$gfu_cmd_q' "$3"='$gfu_cmd_date' "$4"='$gfu_cmd_con_check' "$5"='$gfu_con_check_ptrn'
}

# compares current validated entries count to previous one
check_entries_cnt_drop() {
	list_id="$1"

	if [ "$valid_s_cnt" = 0 ]; then
		echolog -warn "validated 0 IP ranges for list '$purple$list_id$n_c'. Perhaps the country code is incorrect?${_nl}"
		return 1
	fi

	# Check if entries count decreased dramatically compared to the old list
	check_prev_list "$list_id"
	if [ "$prev_s_cnt" ] && [ "$prev_s_cnt" != 0 ]; then
		# compare fetched entries count to old entries count, get result in %
		s_percents="$((valid_s_cnt * 100 / prev_s_cnt))"
		if [ $s_percents -lt 60 ]; then
			echolog -warn "validated IP ranges count '$valid_s_cnt' in the fetched list '$purple$list_id$n_c'" \
			"is ${s_percents}% of '$prev_s_cnt' IP ranges in the existing list dated '$prev_date_compat'." \
			"Not updating the list."
			return 1
		else
			debugprint "Validated $family IP ranges count for list '$purple$list_id$n_c' is ${s_percents}% of the count in the old list."
			:
		fi
	fi
}


#### Check for valid DL source
case "${src_type}" in
	country)
		valid_srcs="${VALID_SRCS_COUNTRY}"
		def_src="${DEF_SRC_COUNTRY}" ;;
	asn)
		valid_srcs="${VALID_SRCS_ASN}"
		def_src="${DEF_SRC_ASN}" ;;
	*) die_f "Invalid source type '${src_type}'."
esac

dl_src="${src_arg:-"$def_src"}"
is_alphanum "$dl_src" && tolower dl_src && is_included "$dl_src" "$valid_srcs" ||
	die_f "Invalid source for type '${src_type}': '$dl_src'"
toupper dl_src_cap "$dl_src"


#### List ID's
get_exclusions excl_lists "$src_type"
[ "$src_type" != country ] || load_cca2 "$script_dir/cca2.list" || die_f
san_list_ids valid_lists "$lists_arg" "$src_type" "$excl_lists" || die_f
unset failed_lists fetched_lists
case "$src_type" in
	country)
		# groups lists by registry
		# populates $registries, fetch_lists_arr
		group_lists_by_registry
		[ "$registries" ] || die_f "$FAIL determine relevant regions." ;;
esac

#### Output dirs
iplist_dir_f="${iplist_dir_f%/}"
[ "$iplist_dir_f" ] || die_f "Specify iplist directory with '-p <path-to-dir>'."

FETCH_TMP_DIR=${GEOTEMP_DIR:-"/tmp"}/fetch

# Conn check url
case "$dl_src" in
	ripe) con_check_url="${ripe_url_api%%/*}" ;;
	ipdeny) con_check_url="${ipdeny_ipv4_url%%/*}" ;;
	# the site root returns 403, so check a country list URL instead
	ip2location) con_check_url="${ip2location_url%%/*}/ipv4/country/cidr/us" ;;
	ipinfo_app) con_check_url="${ipinfo_app_url%%/*}" ;;
	maxmind)
		checkvars maxmind_url mm_license_type mm_acc_id mm_license_key
		con_check_url="${maxmind_url%%/*}"

		case "$mm_license_type" in
			free) mm_db_name=GeoLite2 ;;
			paid) mm_db_name=GeoIP2 ;;
			*) die_f "unexpected MaxMind license type '$mm_license_type'"
		esac ;;
	ipinfo)
		checkvars ipinfo_url ipinfo_license_type ipinfo_token
		con_check_url="${ipinfo_url%%/*}"
		case "$ipinfo_license_type" in
			lite|core|plus) ipinfo_db_name="$ipinfo_license_type" ;;
			*) die_f "unexpected IPinfo license type '$ipinfo_license_type'"
		esac ;;
	*) die_f "Unexpected fetch source '$dl_src'."
esac

#### Fetch util
get_fetch_util fetch_cmd fetch_cmd_q fetch_cmd_date con_check_cmd con_check_ptrn "$dl_src" "$dl_src_cap"
[ "$GS_DAEMON_MODE" ] && fetch_cmd="$fetch_cmd_q"


trap 'trap - INT TERM HUP QUIT; \
	rm_tmp_f; \
	[ "$keep_fetched_db" = true ] || rm -f "$fetched_db_path"; \
	rm -rf "$FETCH_TMP_DIR"; \
	exit' \
		INT TERM HUP QUIT

rm -rf "$FETCH_TMP_DIR"
dir_mk -n "${iplist_dir_f:?}" &&
dir_mk -n "${FETCH_TMP_DIR:?}" &&
dir_mk -n "${FETCH_RES_FILE%/*}" || die_f

printf '\n%s\n' "Using ${fetch_cmd%% *} for download."

#### Connectivity check
debugprint "conn check command: '$con_check_cmd \"https://$con_check_url\"'"
[ "$dl_src" = ipdeny ] && printf '\n%s' "Note: IPDENY server may be unresponsive at round hours."

printf '\n%s' "Checking connectivity... "
con_check_file=${FETCH_TMP_DIR}/geoip-shell-conn-check
$con_check_cmd "https://$con_check_url" 1>"$con_check_file" 2>&1 || {
	rv=$?
	if ! grep -E "${con_check_ptrn}" "$con_check_file" 1>/dev/null; then
		rm -f "$con_check_file"
		echolog -err "${_nl}${con_check_cmd%% *} returned error code $rv for command:" "$con_check_cmd \"https://$con_check_url\""
		die_f 254 "Connection attempt to the $dl_src_cap server failed."
	fi
}
OK
rm -f "$con_check_file"

[ -n "$datadir" ] && status_file="${datadir}/status"
for f in "$status_file" "$FETCH_RES_FILE"; do
	[ -z "$f" ] || [ -f "$f" ] || touch "$f" || die_f "$FAIL create file '$f'."
done


#### Main

# read info about previous fetch from the status file
if [ "$status_file" ] && [ -s "$status_file" ]; then
	getstatus main_status "$status_file"
else
	debugprint "Status file '$status_file' is empty or doesn't exist."
	:
fi

check_updates

# process list IDs
if [ "$l_names_need_update" ] && { [ "$dl_src" = maxmind ] || [ "$dl_src" = ipinfo ]; }; then
	fetch_ipinfo_maxmind || { rm_tmp_f; die_f; }
fi

if [ -n "$l_names_need_update" ]; then
	checkvars families
	for l_name in $l_names_need_update; do
		process_l_name "$l_name"
	done
else
	echolog "No IP lists to update."
fi


### Report fetch results via FETCH_RES_FILE
if [ "$FETCH_RES_FILE" ]; then
	subtract_a_from_b "$fetched_lists $up_to_date_lists" "$failed_lists" failed_lists
	setstatus fetch_res "$FETCH_RES_FILE" "fetched_lists=$fetched_lists" "failed_lists=$failed_lists" ||
		die_f "$FAIL write to file '$FETCH_RES_FILE'."
fi

if [ "$status_file" ]; then
	list_dates_str=
	get_a_arr_keys list_date_arr list_ids
	for list_id in $list_ids; do
		get_a_arr_val list_date_arr "$list_id" prev_date
		list_dates_str="${list_dates_str}prev_date_${list_id}_${dl_src}=${prev_date}${_nl}"
	done

	ips_cnt_str=
	# convert array contents to formatted multi-line string for writing to the status file
	get_a_arr_keys entries_cnt_arr list_ids
	for list_id in $list_ids; do
		get_a_arr_val entries_cnt_arr "$list_id" entries_cnt
		ips_cnt_str="${ips_cnt_str}prev_ips_cnt_${list_id}_${dl_src}=${entries_cnt}${_nl}"
	done

	[ "$ips_cnt_str" ] || [ "$list_dates_str" ] && {
		newifs "$_nl" fetch
		set -- ${ips_cnt_str}${list_dates_str}
		oldifs fetch
		setstatus main_status "$status_file" "$@" || die_f "$FAIL write to file '$status_file'."
	}
fi

die_f 0
