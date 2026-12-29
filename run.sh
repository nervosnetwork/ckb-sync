#!/bin/bash

# No arguments: follow env.txt for the scheduled latest public release cycle.
# An explicit source: start one fresh mainnet round, then return to that cycle.
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != "ckb" && "$1" != "ckb-private" ) ]]; then
	echo "用法: bash run.sh [ckb|ckb-private]" >&2
	exit 1
fi
cd -- "$(dirname -- "${BASH_SOURCE[0]}")" || exit 1

release_repo="${1:-ckb}"
if ! command -v flock >/dev/null 2>&1; then
	echo "需要 util-linux 提供的 flock 命令" >&2
	exit 1
fi
exec 9> .ckb-sync-run.lock || exit 1
if ! flock -n 9; then
	if [[ $# -eq 0 ]]; then
		echo "[info] Another sync/report task is running; skip this scheduled invocation"
		exit 0
	fi
	echo "[info] Another sync/report task holds the lock; waiting to start a new round"
	flock 9 || exit 1
fi

PORT_MAINNET=8114
PORT_TESTNET=8124

if [[ $# -eq 1 ]]; then
	# Keep the existing state on a failed manual start. Only persist after sync.
	mode="1"
	is_exec="1"
else
	# A pending restart still owns the scheduled round, even if env.txt was deleted.
	exec 8> .ckb-sync-restart.lock || exit 1
	if ! flock -n 8; then
		echo "[info] A periodic restart is already pending"
		exit 0
	fi

	if [[ ! -f env.txt ]]; then
		echo "1" >env.txt
		echo "1" >>env.txt
		echo "[info] env.txt not found, created with default values:"
		cat env.txt
	fi

	mode=$(sed -n '1p' env.txt)
	is_exec=$(sed -n '2p' env.txt)
fi

current_time=$(TZ='Asia/Shanghai' date "+%Y-%m-%d %H:%M:%S")

kill_ckb() {
	local port="$1"
	local pids
	# 只抓监听者
	pids=$(sudo lsof -t -iTCP:"$port" -sTCP:LISTEN 2>/dev/null | sort -u)

	if [[ -z "$pids" ]]; then
		echo "$(TZ='Asia/Shanghai' date "+%Y-%m-%d %H:%M:%S") no process found on port $port"
		return 0
	fi

	sudo kill $pids 2>/dev/null # ← 不要加引号
	sleep 10

	local still_alive
	still_alive=$(sudo lsof -t -iTCP:"$port" -sTCP:LISTEN 2>/dev/null | sort -u)
	if [[ -n "$still_alive" ]]; then
		echo "$(TZ='Asia/Shanghai' date "+%Y-%m-%d %H:%M:%S") still alive → force killing..."
		sudo kill -9 $still_alive 2>/dev/null # ← 不要加引号
	fi

	if sudo lsof -t -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then
		echo "$(TZ='Asia/Shanghai' date "+%Y-%m-%d %H:%M:%S") WARNING: port $port still occupied after kill attempts"
	else
		echo "$(TZ='Asia/Shanghai' date "+%Y-%m-%d %H:%M:%S") done killing processes on port $port"
	fi
}

if [[ "$is_exec" == "0" ]]; then
	case "$mode" in
	1 | 2)
		echo "$current_time No restart for ckb in this test round"
		exit 0
		;;
	3 | 4)
		checkout_dir=$PWD
		if [[ "$mode" == "3" ]]; then
			node_dirs=(mainnet_ckb_*_x86_64-unknown-linux-gnu)
		else
			node_dirs=(testnet_ckb_*_x86_64-unknown-linux-gnu)
		fi
		if [[ ${#node_dirs[@]} -ne 1 || ! -d "${node_dirs[0]}" ]]; then
			echo "[error] Expected exactly one node directory for restart mode=$mode" >&2
			exit 1
		fi
		cd -- "${node_dirs[0]}" || exit 1
		kill_ckb "$PORT_MAINNET"
		kill_ckb "$PORT_TESTNET"

		# Only serialize periodic countdowns during the delay. Keep this working
		# directory so we can detect if another round replaces it by name.
		echo "[info] Waiting 180 seconds before periodic restart (mode=$mode)"
		exec 9>&-
		sleep 180 8>&- || exit 1
		exec 9> "$checkout_dir/.ckb-sync-run.lock" || exit 1
		flock 9 8>&- || exit 1

		if [[ ! . -ef "$checkout_dir/${node_dirs[0]}" ||
			! -f "$checkout_dir/env.txt" ||
			$(sed -n '1p' "$checkout_dir/env.txt") != "$mode" ||
			$(sed -n '2p' "$checkout_dir/env.txt") != "0" ]]; then
			echo "[info] Skipped periodic restart because the test round changed"
			exit 0
		fi
		if sudo lsof -t -iTCP:"$PORT_MAINNET" -sTCP:LISTEN >/dev/null 2>&1 ||
			sudo lsof -t -iTCP:"$PORT_TESTNET" -sTCP:LISTEN >/dev/null 2>&1; then
			echo "[info] Skipped periodic restart because a CKB RPC port is already listening"
			exit 0
		fi
		setsid -f ./ckb run >/dev/null 2>&1 </dev/null 8>&- 9>&-
		exit $?
		;;
	*) ;;
	esac
fi

if [[ $# -eq 0 ]]; then
	exec 8>&-
fi

expected_version_file=""
cleanup_expected_version_file() {
	if [[ -n "$expected_version_file" ]]; then
		rm -f -- "$expected_version_file"
	fi
}
trap cleanup_expected_version_file EXIT

if [[ $# -eq 1 ]]; then
	expected_version_file=$(mktemp "$PWD/.ckb-sync-expected-version.XXXXXX") || exit 1
fi

case "$mode" in
1)
	echo "$current_time Run mode=1 -> bash sync.sh main 0 $release_repo"
	CKB_SYNC_EXPECTED_VERSION_FILE="$expected_version_file" bash sync.sh main 0 "$release_repo" --stop-both 9>&- || exit $?
	;;
2)
	echo "$current_time Run mode=2 → bash sync.sh test 0"
	bash sync.sh test 0 "$release_repo" --stop-both 9>&- || exit $?
	;;
3)
	echo "$current_time Run mode=3 → bash sync.sh main 1"
	bash sync.sh main 1 "$release_repo" --stop-both 9>&- || exit $?
	;;
4)
	echo "$current_time Run mode=4 → bash sync.sh test 1"
	bash sync.sh test 1 "$release_repo" --stop-both 9>&- || exit $?
	;;
*)
	echo "$current_time Invalid mode: $mode (should be 1~4)"
	exit 1
	;;
esac

if [[ $# -eq 1 ]]; then
	# sync.sh launches CKB in the background; a successful shell exit alone does
	# not prove that the requested node started. Check its RPC version first.
	expected_version=""
	IFS= read -r expected_version <"$expected_version_file" || true
	expected_version="${expected_version%$'\r'}"
	if [[ -z "$expected_version" ]]; then
		echo "[error] Expected CKB version was not recorded by sync.sh; env.txt was not updated" >&2
		exit 1
	fi
	ready=0
	for ((attempt = 0; attempt < 30; attempt++)); do
		if curl -fsS --noproxy '*' --max-time 2 \
			-H 'Content-Type: application/json' \
			-d '{"id":1,"jsonrpc":"2.0","method":"local_node_info","params":[]}' \
			http://127.0.0.1:8114 2>/dev/null |
			jq -e --arg expected "$expected_version" '(.result.version // "") as $v | $v != "" and ($v == $expected or ($v | startswith($expected + " ")))' >/dev/null 2>&1; then
			ready=1
			break
		fi
		sleep 1
	done
	if [[ "$ready" != 1 ]]; then
		echo "[error] Mainnet RPC did not report $expected_version; env.txt was not updated" >&2
		exit 1
	fi
fi

printf '%s\n0\n' "$mode" > env.txt || exit 1
echo "[info] Updated env.txt -> mode=$mode is_exec=0"
