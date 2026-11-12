#!/bin/bash

# No arguments: follow env.txt for the scheduled public 210 cycle.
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
if [[ $# -eq 1 ]]; then
	echo "[info] Waiting for any active sync/report task before starting a new round"
	flock 9 || exit 1
else
	if ! flock -n 9; then
		echo "[info] Another sync/report task is running; skip this scheduled invocation"
		exit 0
	fi
fi

PORT_MAINNET=8114
PORT_TESTNET=8124

if [[ $# -eq 1 ]]; then
	# Keep the existing state on a failed manual start. Only persist after sync.
	mode="1"
	is_exec="1"
else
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
		kill_ckb "$PORT_MAINNET"
		kill_ckb "$PORT_TESTNET"

		if [[ "$mode" == "3" ]]; then
			cd mainnet_ckb_*_x86_64-unknown-linux-gnu || exit
			sleep 180
			setsid -f ./ckb run >/dev/null 2>&1 </dev/null 9>&-
		else
			cd testnet_ckb_*_x86_64-unknown-linux-gnu || exit
			sleep 180
			setsid -f ./ckb run >/dev/null 2>&1 </dev/null 9>&-
		fi
		exit 0
		;;
	*) ;;
	esac
fi

case "$mode" in
1)
	echo "$current_time Run mode=1 -> bash sync.sh main 0 $release_repo"
	bash sync.sh main 0 "$release_repo" --stop-both 9>&- || exit $?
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
	expected_version="0.210."
	if [[ "$release_repo" == "ckb-private" ]]; then expected_version="0.211."; fi
	ready=0
	for ((attempt = 0; attempt < 30; attempt++)); do
		if curl -fsS --noproxy '*' --max-time 2 \
			-H 'Content-Type: application/json' \
			-d '{"id":1,"jsonrpc":"2.0","method":"local_node_info","params":[]}' \
			http://127.0.0.1:8114 2>/dev/null |
			jq -e --arg prefix "$expected_version" '(.result.version // "") | startswith($prefix)' >/dev/null 2>&1; then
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
