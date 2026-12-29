#!/bin/bash

# 用法：
#   bash sync.sh main 0   # mainnet，不重启
#   bash sync.sh test 1   # testnet，重启
#   bash sync.sh main 0 ckb-private   # 从私有 Release 下载

NET="$1"
RESTART_FLAG="$2"

if [[ $# -gt 4 || ( "$NET" != "main" && "$NET" != "test" ) ]]; then
	echo "用法: bash sync.sh [main|test] [0|1] [ckb|ckb-private]"
	exit 1
fi
if [[ -n "${4:-}" && "${4:-}" != "--stop-both" ]]; then
	echo "Invalid internal stop option: ${4}" >&2
	exit 1
fi

release_repo="${3:-}"
release_repo="${release_repo:-ckb}"
if [[ "$release_repo" != "ckb" && "$release_repo" != "ckb-private" ]]; then
	echo "发布源必须是 ckb 或 ckb-private: $release_repo" >&2
	exit 1
fi

if [[ "$RESTART_FLAG" != "0" && "$RESTART_FLAG" != "1" ]]; then
	echo "第二个参数必须是 0 或 1：0=without_restart，1=restart result"
	exit 1
fi

# 0x0000000000000000000000000000000000000000000000000000000000000000
# 留空表示自动选择最新 Release：
#   - nervosnetwork/ckb         -> 最新正式版（排除 draft / prerelease / -rc 等预发布标签）
#   - nervosnetwork/ckb-private -> 最新已发布版本（含正式版与 -rc，按语义化版本排序）
# 如需临时锁定版本，可手动填写系列（如 "v0.211"，匹配 v0.211.*）、精确 tag（如 "v0.211.0-rc4"）或前缀通配（如 "v0.211.0-rc*"）。
ckb_version_prefix=""
mainnet_assume_valid_target=""
testnet_assume_valid_target=""

# -------- 仅杀掉目标网络端口上的 ckb --------
kill_ckb_by_port() {
	local port="$1" label="$2" graceful="${3:-}"
	if [[ -z "$port" || ! "$port" =~ ^[0-9]+$ ]]; then
		echo "$(TZ='Asia/Shanghai' date "+%Y-%m-%d %H:%M:%S") [WARN] $label: invalid port '$port', skip kill"
		return 0
	fi
	local pids
	if [[ "$graceful" == "graceful" ]]; then
		pids=$(sudo lsof -t -iTCP:"$port" -sTCP:LISTEN 2>/dev/null | sort -u)
	else
		pids=$(sudo lsof -ti:"$port" 2>/dev/null || true)
	fi
	if [[ -n "$pids" ]]; then
		for i in $pids; do
			echo "$(TZ='Asia/Shanghai' date "+%Y-%m-%d %H:%M:%S") killed the $label ckb $i"
			sudo kill "$i" || true
		done
		if [[ "$graceful" == "graceful" ]]; then
			# Match run.sh's scheduled restart: allow database shutdown before
			# forcing any process that is still listening on the RPC port.
			sleep 10
			local still_alive
			still_alive=$(sudo lsof -t -iTCP:"$port" -sTCP:LISTEN 2>/dev/null | sort -u)
			for i in $still_alive; do
				echo "$(TZ='Asia/Shanghai' date "+%Y-%m-%d %H:%M:%S") still alive -> force killing $label ckb $i"
				sudo kill -9 "$i" 2>/dev/null || true
			done
		fi
	fi
}

# -------- 选择网络相关参数 --------
if [[ "$NET" == "main" ]]; then
	LABEL="mainnet"
	RPC_PORT=8114
	METRICS_PORT=8100
	ASSUME_VALID_TARGET="$mainnet_assume_valid_target"
else
	LABEL="testnet"
	RPC_PORT=8124
	METRICS_PORT=8102
	ASSUME_VALID_TARGET="$testnet_assume_valid_target"
fi

# -------- 确认版本和安装包成功后，再停止现有节点 --------
if [[ "$release_repo" == "ckb-private" ]]; then
	if ! command -v gh >/dev/null 2>&1; then
		echo "私有发布源需要 GitHub CLI (gh)，请先安装并登录有访问权限的账号" >&2
		exit 1
	fi
	if ! releases_json=$(gh api --hostname github.com "repos/nervosnetwork/$release_repo/releases?per_page=100"); then
		echo "无法读取私有 Release，请检查 gh 登录状态或 GH_TOKEN 权限" >&2
		exit 1
	fi
else
	if ! releases_json=$(curl -fsS "https://api.github.com/repos/nervosnetwork/ckb/releases?per_page=100"); then
		echo "无法读取公开 Release" >&2
		exit 1
	fi
fi

allow_prerelease=false
if [[ "$release_repo" == "ckb-private" || "$ckb_version_prefix" == *-* ]]; then
	allow_prerelease=true
fi

release_jq_filter='
def parse_version:
	(.tag_name // "") as $tag
	| ([$tag | capture("^v(?<major>[0-9]+)\\.(?<minor>[0-9]+)\\.(?<patch>[0-9]+)(?:-(?<pre>.+))?$")] | first) as $m
	| if $m == null then null
	  else
		($m.pre // "") as $pre
		| (if $pre == "" then
			[1, 3, "", 0]
		  else
			([$pre | capture("^(?<label>[A-Za-z]+)(?<num>[0-9]+)$")] | first) as $pm
			| if $pm != null then
				[0, (if ($pm.label | ascii_downcase) == "rc" then 2 else 1 end), ($pm.label | ascii_downcase), ($pm.num | tonumber)]
			  else
				[0, 0, $pre, 0]
			  end
		  end) as $pre_key
		| [($m.major | tonumber), ($m.minor | tonumber), ($m.patch | tonumber)] + $pre_key
	  end;
($vp | endswith("*")) as $is_wild
| ($vp | sub("\\*+$"; "")) as $vp_prefix
| [
	.[]
	| select(.draft != true and .published_at != null and .published_at != "")
	| select(
		$vp == ""
		or (
			if $is_wild then
				((.tag_name // "") | startswith($vp_prefix))
			else
				((.tag_name // "") == $vp or ((.tag_name // "") | startswith($vp + ".")))
			end
		)
	)
	| select($allow_pre or (.prerelease != true))
	| . as $rel
	| parse_version as $ver
	| select($ver != null)
	| select($allow_pre or ($ver[3] == 1))
	| {rel: $rel, key: ($ver + [.published_at, (.tag_name // "")])}
]
| sort_by(.key)
| last
| .rel // empty
'

if ! release_json=$(printf '%s' "$releases_json" | jq -ce --arg vp "$ckb_version_prefix" --argjson allow_pre "$allow_prerelease" "$release_jq_filter"); then
	if [[ -n "$ckb_version_prefix" ]]; then
		echo "Cannot find CKB release matching $ckb_version_prefix in nervosnetwork/$release_repo" >&2
	else
		echo "Cannot find CKB release in nervosnetwork/$release_repo" >&2
	fi
	exit 1
fi
ckb_version=$(printf '%s' "$release_json" | jq -r '.tag_name')
if [[ -z "$ASSUME_VALID_TARGET" ]]; then
	ASSUME_VALID_TARGET_REPORT="[latest_assume_valid_target.rs](https://github.com/nervosnetwork/${release_repo}/blob/${ckb_version}/util/constant/src/latest_assume_valid_target.rs)"
else
	ASSUME_VALID_TARGET_REPORT="$ASSUME_VALID_TARGET"
fi
echo "Release repository: nervosnetwork/$release_repo"
echo "Latest CKB version: $ckb_version"
tar_name="ckb_${ckb_version}_x86_64-unknown-linux-gnu.tar.gz"

if ! printf '%s' "$release_json" | jq -e --arg name "$tar_name" '.assets[]? | select(.name == $name)' >/dev/null; then
	echo "Cannot find Linux asset: $tar_name" >&2
	exit 1
fi

cache_dir=".release-cache/$release_repo"
archive_path="$cache_dir/$tar_name"
mkdir -p "$cache_dir" || exit 1
if [[ ! -f "$archive_path" ]]; then
	download_dir=$(mktemp -d "$cache_dir/.download.XXXXXX") || exit 1
	if [[ "$release_repo" == "ckb-private" ]]; then
		if ! gh release download "$ckb_version" --repo "github.com/nervosnetwork/$release_repo" --pattern "$tar_name" --dir "$download_dir"; then
			rm -rf -- "$download_dir"
			exit 1
		fi
	elif ! wget -q -O "$download_dir/$tar_name" "https://github.com/nervosnetwork/ckb/releases/download/${ckb_version}/${tar_name}"; then
		rm -rf -- "$download_dir"
		exit 1
	fi
	if [[ ! -s "$download_dir/$tar_name" ]] || ! mv "$download_dir/$tar_name" "$archive_path"; then
		rm -rf -- "$download_dir"
		exit 1
	fi
	rmdir "$download_dir" || exit 1
fi
if ! archive_files=$(tar -tzf "$archive_path"); then
	echo "Invalid CKB archive: $archive_path; remove this cached file and retry" >&2
	exit 1
fi
expected_dir="ckb_${ckb_version}_x86_64-unknown-linux-gnu"
has_ckb_binary=0
while IFS= read -r archive_entry; do
	archive_entry="${archive_entry#./}"
	if [[ "$archive_entry" == /* || "$archive_entry" == .. || "$archive_entry" == ../* || "$archive_entry" == */../* || "$archive_entry" == */.. ]]; then
		echo "Invalid path in CKB archive: $archive_entry" >&2
		exit 1
	fi
	if [[ "$archive_entry" != "$expected_dir" && "$archive_entry" != "$expected_dir/"* ]]; then
		echo "Unexpected directory in CKB archive: $archive_entry" >&2
		exit 1
	fi
	if [[ "$archive_entry" == "$expected_dir/ckb" ]]; then has_ckb_binary=1; fi
done <<< "$archive_files"
if [[ "$has_ckb_binary" != 1 ]]; then
	echo "Cannot find $expected_dir/ckb in CKB archive: $archive_path" >&2
	exit 1
fi

if [[ "${4:-}" == "--stop-both" ]]; then
	kill_ckb_by_port 8114 mainnet graceful
	kill_ckb_by_port 8124 testnet graceful
else
	kill_ckb_by_port "$RPC_PORT" "$LABEL"
fi
sleep 2

# 仅清理本次要用到的网络目录（包含历史的），避免无谓删除另一网络目录
if [[ "$NET" == "main" ]]; then
	sudo rm -rf mainnet_ckb_*_x86_64-unknown-linux-gnu
else
	sudo rm -rf testnet_ckb_*_x86_64-unknown-linux-gnu
fi

# 解包一次，然后拷贝/移动出目标目录
sudo rm -rf "ckb_${ckb_version}_x86_64-unknown-linux-gnu"
tar xzf "$archive_path" || exit 1

if [[ "$NET" == "main" ]]; then
	cp -r "ckb_${ckb_version}_x86_64-unknown-linux-gnu" "mainnet_ckb_${ckb_version}_x86_64-unknown-linux-gnu"
else
	mv "ckb_${ckb_version}_x86_64-unknown-linux-gnu" "testnet_ckb_${ckb_version}_x86_64-unknown-linux-gnu"
fi

# 如需让同步测试跑当前目录上一级的本地 ckb 二进制，取消下面这行注释。
# cp ../ckb "${LABEL}_ckb_${ckb_version}_x86_64-unknown-linux-gnu/ckb"

# -------- 测试报告result文件名逻辑 --------
start_day=$(TZ='Asia/Shanghai' date "+%Y-%m-%d")
if [[ "$RESTART_FLAG" == "0" ]]; then
  result_log="without_restart_result_${start_day}.log"
  other_log="result_${start_day}.log"
else
  result_log="result_${start_day}.log"
  other_log="without_restart_result_${start_day}.log"
fi

# 当天的result文件都要删掉
for f in "$result_log" "$other_log"; do
  if [[ -e "$f" ]]; then
    rm -f -- "$f"
    echo "$f 已被删除"
  fi
done

if [[ "$NET" == "main" ]]; then
	"./mainnet_ckb_${ckb_version}_x86_64-unknown-linux-gnu/ckb" --version >"$result_log"
else
	"./testnet_ckb_${ckb_version}_x86_64-unknown-linux-gnu/ckb" --version >"$result_log"
fi
if [[ -n "${CKB_SYNC_EXPECTED_VERSION_FILE:-}" ]]; then
	ckb_reported_version=""
	IFS= read -r ckb_reported_version <"$result_log" || true
	ckb_reported_version="${ckb_reported_version%$'\r'}"
	ckb_reported_version="${ckb_reported_version#ckb }"
	ckb_reported_version="${ckb_reported_version#v}"
	if [[ -z "$ckb_reported_version" ]]; then
		ckb_reported_version="${ckb_version#v}"
	fi
	if ! printf '%s\n' "$ckb_reported_version" >"$CKB_SYNC_EXPECTED_VERSION_FILE"; then
		echo "[WARN] Failed to record expected CKB version to $CKB_SYNC_EXPECTED_VERSION_FILE" >&2
	fi
fi
echo "release_repo: nervosnetwork/$release_repo" >>"$result_log"

# -------- 初始化 & 修改 ckb.toml --------
if [[ "$NET" == "main" ]]; then
	cd "mainnet_ckb_${ckb_version}_x86_64-unknown-linux-gnu" || exit 1

	sudo ./ckb init --chain mainnet --force
	echo "------------------------------------------------------------"
	grep 'spec =' ckb.toml
	grep 'spec =' ckb.toml | cut -d'/' -f2 | cut -d'.' -f1 >>../"$result_log"

	grep "^listen_address =" ckb.toml
	sed -i 's/^listen_address = .*/listen_address = "0.0.0.0:8114"/' ckb.toml
	grep "^listen_address =" ckb.toml

	grep "^modules =" ckb.toml
	sed -i '/^modules = .*/s/\]/, "Indexer"]/' ckb.toml
	grep "^modules =" ckb.toml

	config_content="
[metrics.exporter.prometheus]
target = { type = \"prometheus\", listen_address = \"0.0.0.0:${METRICS_PORT}\" }

# # Experimental: Monitor memory changes.
[memory_tracker]
# # Seconds between checking the process, 0 is disable, default is 0.
interval = 5
"
	echo "$config_content" >>ckb.toml
	tail -n 8 ckb.toml

	cd ..

else
	cd "testnet_ckb_${ckb_version}_x86_64-unknown-linux-gnu" || exit 1

	sudo ./ckb init --chain testnet --force
	echo "------------------------------------------------------------"
	grep 'spec =' ckb.toml
	grep 'spec =' ckb.toml | cut -d'/' -f2 | cut -d'.' -f1 >>../"$result_log"

	grep "^listen_address =" ckb.toml
	sed -i 's/^listen_address = .*/listen_address = "0.0.0.0:8124"/' ckb.toml
	grep "^listen_address =" ckb.toml

	# listen_addresses 改 8115 -> 8125 （保持你的逻辑）
	grep "^listen_addresses" ckb.toml
	sed -i '/listen_addresses/s/8115/8125/' ckb.toml
	grep "^listen_addresses" ckb.toml

	grep "^modules =" ckb.toml
	sed -i '/^modules = .*/s/\]/, "Indexer"]/' ckb.toml
	grep "^modules =" ckb.toml

	config_content="
[metrics.exporter.prometheus]
target = { type = \"prometheus\", listen_address = \"0.0.0.0:${METRICS_PORT}\" }

# # Experimental: Monitor memory changes.
[memory_tracker]
# # Seconds between checking the process, 0 is disable, default is 0.
interval = 5
"
	echo "$config_content" >>ckb.toml
	tail -n 8 ckb.toml

	cd ..
fi

echo "assume_valid_target: ${ASSUME_VALID_TARGET_REPORT}" >>"$result_log"
echo "rich-indexer type: Not Enabled" >>"$result_log"

# -------- 启动目标网络节点 --------
echo "$(TZ='Asia/Shanghai' date "+%Y-%m-%d %H:%M:%S") start ${LABEL} ckb node"
if [[ "$NET" == "main" ]]; then
	sudo chown -R "$USER:$USER" "mainnet_ckb_${ckb_version}_x86_64-unknown-linux-gnu"
	cd "mainnet_ckb_${ckb_version}_x86_64-unknown-linux-gnu" || exit 1

	if [ -z "${ASSUME_VALID_TARGET}" ]; then
		# 不传 --assume-valid-target 时，CKB 会使用内置的 latest assume-valid target。
		setsid -f ./ckb run >/dev/null 2>&1 </dev/null
	else
		setsid -f ./ckb run --assume-valid-target "$ASSUME_VALID_TARGET" >/dev/null 2>&1 &
	fi
	cd ..

else
	sudo chown -R "$USER:$USER" "testnet_ckb_${ckb_version}_x86_64-unknown-linux-gnu"
	cd "testnet_ckb_${ckb_version}_x86_64-unknown-linux-gnu" || exit 1

	if [ -z "${ASSUME_VALID_TARGET}" ]; then
		setsid -f ./ckb run >/dev/null 2>&1 &
	else
		setsid -f ./ckb run --assume-valid-target "$ASSUME_VALID_TARGET" >/dev/null 2>&1 &
	fi
	cd ..
fi

# -------- 机器信息 & 同步起始时间 --------
echo "$(grep -c ^processor /proc/cpuinfo)C$(free -h | grep Mem | awk '{print $2}' | sed 's/Gi//')G    $(lsb_release -d | sed 's/Description:\s*//')    $(lscpu | grep "Model name" | cut -d ':' -f2 | xargs)" >>"$result_log"
sync_start=$(TZ='Asia/Shanghai' date "+%Y-%m-%d %H:%M:%S")
echo "sync_start: ${sync_start}" >>"$result_log"
