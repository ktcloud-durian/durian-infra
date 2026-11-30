#!/usr/bin/env bash
# 온프렘 노드 수집 대상 파일(node-onprem 잡의 file_sd)을 Tailscale 노드 이름으로 만든다
# 목적: Monitor에서 printf와 $(tailscale ip -4 <이름>)으로 손으로 만들던 targets/onprem.json을
#       저장소의 명령 하나로 만든다. Monitor를 새로 만들어도 같은 명령으로 복구된다.
#
# 사용 (Monitor EC2에서, root 권한):
#   sudo bash main/scripts/monitoring/onprem-targets.sh                      → 기본 4대
#   sudo bash main/scripts/monitoring/onprem-targets.sh k8s-master-a k8s-worker-a → 지정한 이름만
#   sudo bash main/scripts/monitoring/onprem-targets.sh --include-offline     → 응답 없는 노드도 포함
#   ONPREM_TARGETS_FILE=/tmp/onprem.json bash ...                            → 다른 경로에 쓰기 (시험용)
#
# 동작:
#   - 기본 대상: k8s-master-a, k8s-worker-a, k8s-master-b, k8s-worker-b
#   - 이름은 k8s-<role>-<cluster> 형식만 받는다 (role=master|worker, cluster=a|b). 아니면 이유를 출력하고 종료
#     라벨은 이름에서 만든다: cluster, role, name=<이름>  (site=onprem은 Prometheus relabel이 붙임)
#   - 주소는 실행할 때마다 tailscale ip -4 <이름>으로 얻는다
#   - 주소를 못 찾거나 <주소>:9100/metrics가 3초 안에 응답하지 않으면 그 노드는 빼고 WARN
#     (꺼진 노드를 넣으면 NodeDown이 울리기 때문). --include-offline이면 응답이 없어도 넣는다 (주소는 있어야 함)
#   - 넣을 노드가 한 대도 없으면 기존 파일을 바꾸지 않고 오류로 끝낸다
#   - jq로 형식을 검사한 뒤 같은 폴더의 임시 파일에 쓰고 mv로 교체한다 (중간에 깨진 파일이 보이지 않게). 권한 644
#   - Prometheus는 file_sd가 파일 변경을 자동으로 읽으므로 재시작하지 않는다
#
# 필요한 것:
#   - Monitor가 팀 tailnet에 가입되어 있을 것 (tailscale up은 이 스크립트 밖에서 따로 한다)
#   - Tailscale ACL: tag:durian-monitor → 온프렘 노드 tcp:9100 허용
#   - tailscale, jq, curl 명령 (install.sh common()이 설치)
#
# IP를 Git에 넣지 않는 이유:
#   - 저장소가 공개(public)라서 커밋한 주소는 누구나 볼 수 있다 (SEC-01: 내부 주소·식별자 비공개)
#   - Tailscale 주소는 노드를 다시 가입시키면 바뀔 수 있다. 이름만 저장소에 두고 주소는 실행할 때 얻는다
#   - 같은 이유로 이 스크립트는 화면·로그에 IP를 출력하지 않는다 (노드 이름과 포함/제외만 출력)
set -euo pipefail

out="${ONPREM_TARGETS_FILE:-/opt/monitoring/targets/onprem.json}"
include_offline=0
names=()
default_names=(k8s-master-a k8s-worker-a k8s-master-b k8s-worker-b)

usage() { sed -n '6,10p' "$0" | sed 's/^# \{0,1\}//'; }

for arg in "$@"; do
  case "$arg" in
    --include-offline) include_offline=1 ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "ERROR: 알 수 없는 옵션: $arg (--include-offline, --help만 가능)" >&2; exit 2 ;;
    *) names+=("$arg") ;;
  esac
done
[[ ${#names[@]} -gt 0 ]] || names=("${default_names[@]}")

# 이름 형식 검사 (하나라도 틀리면 파일을 건드리지 않고 종료)
bad=0
for n in "${names[@]}"; do
  if [[ ! "$n" =~ ^k8s-(master|worker)-(a|b)$ ]]; then
    echo "ERROR: 이름 형식 오류: $n → k8s-<role>-<cluster> 형식이어야 함 (role=master|worker, cluster=a|b, 예: k8s-master-a)" >&2
    bad=1
  fi
done
[[ $bad -eq 0 ]] || exit 2

for c in tailscale jq curl; do
  command -v "$c" >/dev/null 2>&1 || { echo "ERROR: $c 명령이 없음" >&2; exit 1; }
done
if ! tailscale status >/dev/null 2>&1; then
  echo "ERROR: tailscale에 연결되어 있지 않음 (Monitor가 팀 tailnet에 가입했는지 확인)" >&2
  exit 1
fi

dir=$(dirname "$out")
[[ -d "$dir" ]] || { echo "ERROR: 대상 폴더가 없음: $dir (install.sh ROLE=monitor를 먼저 실행)" >&2; exit 1; }

entries=()
declare -A seen=()
for n in "${names[@]}"; do
  if [[ -n "${seen[$n]:-}" ]]; then echo "WARN: $n 중복 → 한 번만 넣음" >&2; continue; fi
  seen[$n]=1
  role="${n#k8s-}"; role="${role%-*}"; cluster="${n##*-}"

  # 주소는 변수에만 두고 출력하지 않는다
  ip=$(tailscale ip -4 "$n" 2>/dev/null | head -n 1 || true)
  if [[ ! "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
    echo "WARN: $n 제외 (tailnet에서 주소를 찾지 못함: 이름 오타, 미가입, ACL 확인)" >&2
    continue
  fi

  if curl -s -f -o /dev/null --max-time 3 "http://${ip}:9100/metrics" 2>/dev/null; then
    echo "포함: $n (9100 응답 있음)"
  elif [[ $include_offline -eq 1 ]]; then
    echo "WARN: $n 포함 (9100 응답 없음, --include-offline) → NodeDown 경보가 울릴 수 있음" >&2
  else
    echo "WARN: $n 제외 (9100 응답 없음: 노드 꺼짐, node-exporter 중지, ACL tcp:9100 확인)" >&2
    continue
  fi

  entries+=("$(jq -cn --arg t "${ip}:9100" --arg c "$cluster" --arg r "$role" --arg n "$n" \
    '{targets: [$t], labels: {cluster: $c, role: $r, name: $n}}')")
done

if [[ ${#entries[@]} -eq 0 ]]; then
  echo "ERROR: 넣을 노드가 한 대도 없음 → $out 은 바꾸지 않음" >&2
  exit 1
fi

tmp=$(mktemp "$dir/.onprem.json.XXXXXX")
trap 'rm -f "$tmp"' EXIT
printf '%s\n' "${entries[@]}" | jq -s '.' > "$tmp"

# 형식 검사: 배열, 항목마다 대상 1개(:9100)와 라벨 3개
if ! jq -e 'type == "array" and length > 0 and all(.[];
      (.targets | length == 1 and (.[0] | test(":9100$")))
      and (.labels | has("cluster") and has("role") and has("name")))' "$tmp" >/dev/null; then
  echo "ERROR: 만든 JSON 형식이 올바르지 않음 → $out 은 바꾸지 않음" >&2
  exit 1
fi

chmod 644 "$tmp"
if [[ -f "$out" ]] && cmp -s "$tmp" "$out"; then
  echo "변경 없음: $out (${#entries[@]}대)"
  exit 0
fi
mv -f "$tmp" "$out"
trap - EXIT
echo "완료: $out 갱신 (${#entries[@]}대). Prometheus가 file_sd로 자동 반영 (재시작 안 함)"
echo "확인: curl -s http://localhost:9090/api/v1/targets | jq -r '.data.activeTargets[] | select(.labels.job==\"node-onprem\") | .labels.name + \" \" + .health'"
