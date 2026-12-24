#!/usr/bin/env bash
# setup.sh v1 (2026-12-24) - 깃허브 우편함 설치
#
# 서버에서 opc 계정으로 실행한다. 여러 번 실행해도 안전하다.
#   bash m.sh            우편함 설치, 멈춤 원인 타이머 끄기, (새 키가 있으면) 키 바꾸기, 수집기 다시 켜기
#   bash m.sh --remove   우편함만 지운다
#
# 우편함이 하는 일은 다섯 가지뿐이다: 상태 보기, 로그 보기, 키움 연결 시험, 수집기 다시 켜기, 요약 올리기.
# 주문 기능, 키를 보여주는 기능, 임의 명령 실행은 없다.
set -u
export LC_ALL=C.UTF-8
KW=/home/opc/kiwoom
AGENT=$KW/kw_mailbox.py
PY=${KW_PY:-/usr/bin/python3}
CRON_LINE="2-57/5 * * * * cd $KW && /usr/bin/flock -n /tmp/kw_mailbox.lock /usr/bin/timeout 280 /usr/bin/python3 kw_mailbox.py >> kw_mailbox.log 2>&1"

say() { printf '%s\n' "$*"; }
die() {
  say ""
  say "멈췄습니다: $*"
  say "이 화면을 캡처해서 클로드에게 보내주세요."
  exit 1
}

# 예약 목록에서 우편함 줄만 넣거나 뺀다. 나머지 줄은 그대로 두고, 이상하면 되돌린다.
cron_set() {
  local cur new bak before after want
  cur=$(mktemp); new=$(mktemp)
  crontab -l > "$cur" 2>/dev/null
  grep -q 'order\.py' "$cur" || { rm -f "$cur" "$new"; die "예약 목록이 예상과 달라서 건드리지 않았습니다"; }
  bak=/home/opc/cron.bak.$(date +%Y%m%d-%H%M%S)
  cp "$cur" "$bak"
  grep -v 'kw_mailbox\.py' "$cur" > "$new"
  want=0
  if [ "$1" = add ]; then echo "$CRON_LINE" >> "$new"; want=1; fi
  before=$(grep -v 'kw_mailbox\.py' "$cur" | md5sum)
  crontab "$new"
  after=$(crontab -l 2>/dev/null | grep -v 'kw_mailbox\.py' | md5sum)
  if [ "$before" != "$after" ] || [ "$(crontab -l 2>/dev/null | grep -c 'kw_mailbox\.py')" != "$want" ]; then
    crontab "$bak"
    rm -f "$cur" "$new"
    die "예약 목록을 바꾸지 못해서 원래대로 되돌렸습니다"
  fi
  rm -f "$cur" "$new"
}

[ "$(id -un)" = opc ] || die "opc 계정이 아닙니다"
[ -f "$KW/collect.py" ] || die "수집기 폴더를 찾지 못했습니다"

if [ "${1:-}" = "--remove" ]; then
  cron_set remove
  rm -rf "$AGENT" "$KW/kw_mailbox.d"
  say "우편함을 지웠습니다."
  exit 0
fi

[ -s /home/opc/.kw_exp_token ] && [ -s /home/opc/.kw_exp_conf ] || die "깃허브 토큰 파일이 없습니다"
sudo -n true 2>/dev/null || die "관리자 권한을 쓸 수 없습니다"

say ""
say "[1/4] 우편함 설치"
cat > "$AGENT.new" <<'PYEOF'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""kw_mailbox.py v1 - 깃허브 우편함 (프로젝트 문서 109)

크론이 5분마다 부른다. kw-status 저장소의 mailbox 가지에서 request.json 을 읽고,
처음 보는 요청이면 아래 COMMANDS 에 있는 것만 실행해 result.txt 로 답한다.

  - 임의 명령은 실행하지 않는다. 주문 기능도, 키를 보여주는 기능도 없다.
  - 저장소가 공개이므로 결과는 전부 mask() 를 거친다.
  - 수집 시간(평일 08:28~09:03, 15:10~15:36)에는 아무것도 하지 않는다.
  - 끄기: touch /home/opc/kiwoom/MAILBOX_OFF

요청 형식 (request.json)
  {"id": "20261224-1800-a", "ts": 1798102800, "cmds": [["status"], ["log", "service"]]}
  id 는 매번 새로, ts 는 보낸 시각(epoch 초). 24시간 지난 요청은 실행하지 않는다.
"""
import base64
import glob
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime, timedelta

HOME = "/home/opc"
KW = "/home/opc/kiwoom"
API = os.environ.get("KW_API", "https://api.github.com")
BRANCH = "mailbox"
BOX = os.path.join(KW, "kw_mailbox.d")
STATE = os.path.join(BOX, "state.json")
RESULT = os.path.join(BOX, "last_result.txt")
OFF = os.path.join(KW, "MAILBOX_OFF")
CONFIG = os.path.join(KW, "config.json")
KEYS = ("mock_appkey", "mock_secretkey")
PY = sys.executable or "/usr/bin/python3"
MAX_CMDS = 6


def note(msg):
    print("%s %s" % (datetime.now().strftime("%m-%d %H:%M:%S"), msg), flush=True)


def busy(t=None):
    """수집 시간인가"""
    t = t or datetime.now()
    hm = t.hour * 100 + t.minute
    return t.weekday() < 5 and (828 <= hm < 903 or 1510 <= hm < 1536)


# ------------------------------------------------------------ 가림 처리
def read(path, limit=4096):
    try:
        with open(path, "r", errors="replace") as f:
            return f.read(limit)
    except Exception:
        return ""


def secrets():
    """서버에 있는 키·토큰·계좌번호의 실제 값. 결과에 그대로 나오면 지운다."""
    vals = set()

    def walk(x):
        if isinstance(x, dict):
            for v in x.values():
                walk(v)
        elif isinstance(x, list):
            for v in x:
                walk(v)
        elif isinstance(x, (str, int)) and len(str(x)) >= 6:
            vals.add(str(x))

    for p in glob.glob(CONFIG + "*"):
        try:
            walk(json.loads(read(p, 65536)))
        except Exception:
            pass
    for p in (os.path.join(HOME, ".kw_exp_token"), os.path.join(KW, "rebalance", "account.txt")):
        for w in read(p).split():
            if len(w) >= 6:
                vals.add(w)
    return sorted(vals, key=len, reverse=True)


MONEY = re.compile(r"pnl|profit|p&l|returns?_pct|yield_pct|win_rate|수익률|손익|승률|평가금액", re.I)
LONG = re.compile(r"[A-Za-z0-9_\-]{20,}")
IP = re.compile(r"(?<![\d.])\d{1,3}(?:\.\d{1,3}){3}(?![\d.])")
NUM = re.compile(
    r"(?P<keep>"
    r"\d{4}-\d\d-\d\d(?:[T ]\d\d:\d\d(?::\d\d)?)?(?:[+-]\d\d:?\d\d)?"      # 날짜와 시각
    r"|20\d{6}(?=\.jsonl)"                                                   # 수집 파일 이름
    r"|RC\d{3,5}|(?<=\[)\d{4}(?=[:\]])|(?<=code )\d{4}\b|(?<=code=)\d{4}\b"  # 오류 코드
    r"|(?<=line )\d+|(?<=rows=)\d+|(?<=valid=)\d+|(?<=fail=)\d+|(?<=restarts=)\d+"
    r"|(?<=mem_avail=)\d+|(?<=swap_used=)\d+|(?<=[A-Za-z_])\d{4}(?!\d))"
    r"|\d{1,3}(?:,\d{3})+|\d{4,}")


def mask(text):
    text = str(text)
    for s in secrets():
        text = text.replace(s, "<가림>")
    out = []
    for ln in text.splitlines():
        if MONEY.search(ln):
            out.append("(손익 관련 줄이라 가림)")
            continue
        ln = LONG.sub(lambda m: "<가림>" if re.search(r"\d", m.group(0)) and re.search(r"[A-Za-z]", m.group(0))
                      else m.group(0), ln)
        ln = IP.sub("<주소>", ln)
        ln = NUM.sub(lambda m: m.group(0) if m.group("keep") else "#", ln)
        out.append(ln[:240])
    return "\n".join(out)


# ------------------------------------------------------------ 정해진 일
def run(cmd, timeout=40):
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                           timeout=timeout, cwd=KW)
        return p.returncode, p.stdout.decode("utf-8", "replace").strip()
    except subprocess.TimeoutExpired:
        return 124, "(시간 초과 %d초)" % timeout
    except Exception as e:
        return 127, "(실행 실패 %s)" % type(e).__name__


def tail(path, n, start=0):
    """파일 끝 n줄. 큰 로그를 통째로 읽지 않는다."""
    try:
        with open(path, "rb") as f:
            f.seek(0, 2)
            size = f.tell()
            f.seek(max(start, size - 65536, 0))
            return f.read().decode("utf-8", "replace").splitlines()[-n:]
    except Exception:
        return []


def svc():
    return (run(["systemctl", "is-active", "kiwoom"])[1].splitlines() or ["?"])[-1]


def c_status(_=None):
    out = ["now=%s" % datetime.now().strftime("%Y-%m-%dT%H:%M:%S")]
    props = ("ActiveState", "SubState", "Result", "NRestarts", "ExecMainStatus")
    cmd = ["systemctl", "show", "kiwoom", "--no-pager"]
    for p in props:
        cmd += ["-p", p]
    s = dict(x.split("=", 1) for x in run(cmd)[1].splitlines() if "=" in x)
    out.append("svc=%s/%s result=%s exit=%s restarts=%s" % (
        s.get("ActiveState", "?"), s.get("SubState", "?"), s.get("Result", "?"),
        s.get("ExecMainStatus", "?"), s.get("NRestarts", "?")))
    try:
        out.append("up_hours=%.1f" % (float(read("/proc/uptime").split()[0]) / 3600))
        m = dict((a.rstrip(":"), int(b)) for a, b in re.findall(r"(\w+:)\s+(\d+)", read("/proc/meminfo")))
        out.append("mem_avail=%dMB swap_used=%dMB" % (
            m["MemAvailable"] // 1024, (m["SwapTotal"] - m["SwapFree"]) // 1024))
        d = os.statvfs("/")
        out.append("disk_free=%.1fGB" % (d.f_bavail * d.f_frsize / 1e9))
    except Exception as e:
        out.append("(메모리·디스크 읽기 실패 %s)" % type(e).__name__)
    out.append("dnf_timer=%s" % (run(["systemctl", "is-enabled", "dnf-makecache.timer"])[1] or "?"))
    files = sorted(glob.glob(os.path.join(KW, "auction", "2*.jsonl")))
    out.append("last_auction_file=%s" % (os.path.basename(files[-1]) if files else "none"))
    try:
        c = json.loads(read(CONFIG, 65536))
        out.append("config=%s modified=%s" % (
            " ".join("%s:%s" % (k, "있음" if c.get(k) else "없음") for k in KEYS),
            datetime.fromtimestamp(os.path.getmtime(CONFIG)).strftime("%Y-%m-%d %H:%M")))
    except Exception as e:
        out.append("config=읽기 실패 %s" % type(e).__name__)
    cron = [x for x in run(["crontab", "-l"])[1].splitlines() if x.strip() and not x.startswith("#")]
    out.append("cron=%d줄 %s" % (len(cron), " ".join(
        (re.findall(r"[\w-]+\.(?:py|sh)|shutdown", x) or ["기타"])[0] for x in cron)))
    out.append("timers:")
    for x in run(["systemctl", "list-timers", "--no-pager", "--no-legend"])[1].splitlines()[:8]:
        out.append("  " + " ".join(x.split()))
    return "\n".join(out)


FILES = {"collect": ("collect.log", 40), "order": ("order.log", 40), "export": ("export.log", 15),
         "snap": ("snap1528.log", 15), "mailbox": ("kw_mailbox.log", 20)}


def journal(args, n):
    rc, s = run(["sudo", "-n", "journalctl", "--no-pager", "-o", "short-iso", "-n", str(n)] + args)
    # "시각 호스트이름 프로그램[번호]: 내용" 에서 호스트이름과 번호를 뺀다
    return [re.sub(r"^(\S+?)(?:[+-]\d{4})? \S+ ([^\s\[:]+)(?:\[\d+\])?: ", r"\1 \2: ", x) for x in s.splitlines()]


def c_log(which):
    if which == "service":
        return "\n".join(journal(["-u", "kiwoom"], 40)) or "(기록 없음)"
    if which == "kernel":
        hit = [x for x in journal(["-k"], 500) if re.search(r"oom|out of memory", x, re.I)]
        return "\n".join(hit[-8:]) or "(메모리 부족 기록 없음)"
    name, n = FILES[which]
    return "\n".join(tail(os.path.join(KW, name), n)) or "(기록 없음)"


TOKEN_TEST = r'''
import importlib.util, os, re, sys
KW = sys.argv[1]
def load(n):
    s = importlib.util.spec_from_file_location(n, os.path.join(KW, n + ".py"))
    m = importlib.util.module_from_spec(s); s.loader.exec_module(m); return m
try:
    c = load("collect")
    t = c.token(*c.cfg())
    assert t, "빈 토큰"
except BaseException as e:
    print("TOKEN FAIL %s: %s" % (type(e).__name__, str(e)[:400])); sys.exit(1)
print("TOKEN OK")
try:
    st, d = load("order").call(t, "/api/dostk/acnt", "ka00001", {})
    if str(d.get("return_code")) != "0":
        print("ACCOUNT FAIL %s" % str(d.get("return_msg"))[:300]); sys.exit(0)
    now = re.sub(r"\D", "", str(d.get("acctNo") or ""))
    try:
        old = re.findall(r"\d{8,}", open(os.path.join(KW, "rebalance", "account.txt")).read())
    except Exception:
        old = []
    print("ACCOUNT OK " + ("(비교할 기록 없음)" if not old else "(전과 같은 계좌)" if now and any(now.startswith(x) or x.startswith(now) for x in old) else "(계좌번호가 바뀜)"))
except BaseException as e:
    print("ACCOUNT ? %s: %s" % (type(e).__name__, str(e)[:200]))
'''


def c_token(_=None):
    return run([PY, "-c", TOKEN_TEST, KW], 90)[1] or "(출력 없음)"


def c_restart(_=None):
    now = datetime.now()
    if svc() == "active" and (busy(now) or busy(now + timedelta(minutes=4))):
        return "거절: 수집 시간이라 켜져 있는 수집기를 건드리지 않는다"
    log = os.path.join(KW, "collect.log")
    size = os.path.getsize(log) if os.path.exists(log) else 0
    run(["sudo", "-n", "systemctl", "reset-failed", "kiwoom"])
    rc, s = run(["sudo", "-n", "systemctl", "restart", "kiwoom"], 60)
    started = False
    for _i in range(9):
        time.sleep(5)
        if any("collector start" in x for x in tail(log, 200, size)):
            started = True
            break
    return "재시작 rc=%d %s\n시작 기록=%s\nsvc=%s" % (rc, s, "있음" if started else "없음", svc())


def c_export(_=None):
    return run([PY, "export_status.py"], 90)[1] or "(출력 없음)"


COMMANDS = {
    "status": (c_status, (None,)),
    "log": (c_log, ("service", "kernel") + tuple(FILES)),
    "token": (c_token, (None,)),
    "restart": (c_restart, (None,)),
    "export": (c_export, (None,)),
}


def execute(rid, cmds, extra=""):
    out = []
    for item in cmds[:MAX_CMDS]:
        ok = isinstance(item, list) and 1 <= len(item) <= 2 and all(isinstance(x, str) for x in item)
        name, arg = (item[0], item[1] if len(item) == 2 else None) if ok else (None, None)
        if name not in COMMANDS or arg not in COMMANDS[name][1]:
            out.append("=== 거절: 목록에 없는 요청 ===")
            continue
        try:
            body = COMMANDS[name][0](arg)
        except Exception as e:
            body = "(오류 %s: %s)" % (type(e).__name__, e)
        out.append("=== %s%s ===" % (name, " " + arg if arg else ""))
        out.append(mask(body))
    head = ["id=%s" % rid, "done=%s" % datetime.now().strftime("%Y-%m-%dT%H:%M:%S")]
    if extra:
        head.append(mask(extra))
    return "\n".join(head + out)[:16000] + "\n"


# ------------------------------------------------------------ 깃허브
def api(method, path, data=None, etag=None):
    """-> (http 코드, 응답, etag). 연결 자체가 안 되면 코드 0"""
    c = dict(x.strip().split("=", 1) for x in read(os.path.join(HOME, ".kw_exp_conf")).splitlines() if "=" in x)
    url = "%s/repos/%s/%s/contents/%s" % (API, c.get("GH_USER"), c.get("GH_REPO"), path)
    rq = urllib.request.Request(url + ("?ref=" + BRANCH if method == "GET" else ""), method=method)
    rq.add_header("Authorization", "token " + read(os.path.join(HOME, ".kw_exp_token")).strip())
    rq.add_header("Accept", "application/vnd.github+json")
    rq.add_header("User-Agent", "curl/7.76.1")
    if etag:
        rq.add_header("If-None-Match", etag)
    body = None
    if data is not None:
        rq.add_header("Content-Type", "application/json")
        body = json.dumps(data).encode()
    try:
        with urllib.request.urlopen(rq, body, timeout=25) as r:
            return r.status, json.loads(r.read().decode("utf-8")), r.headers.get("ETag")
    except urllib.error.HTTPError as e:
        return e.code, None, None
    except Exception:
        return 0, None, None


def upload(text, rid):
    code = 0
    for i in range(3):
        if i:
            time.sleep(3)
        code, cur, _e = api("GET", "result.txt")
        if code not in (200, 404):
            if code in (401, 403):
                break
            continue
        data = {"message": "mailbox result %s" % rid, "branch": BRANCH,
                "content": base64.b64encode(text.encode("utf-8")).decode()}
        if code == 200 and cur:
            data["sha"] = cur.get("sha")
        code = api("PUT", "result.txt", data)[0]
        if code in (200, 201):
            return code
        if code in (401, 403):
            break
    return code


def save(path, text, mode=0o644):
    tmp = path + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(text)
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def poll():
    if os.path.exists(OFF) or busy():
        return 0
    os.makedirs(BOX, exist_ok=True)
    try:
        st = json.loads(read(STATE, 65536))
    except Exception:
        st = {}

    if st.get("pending"):                                 # 지난번에 못 올린 답부터 다시 올린다
        if upload(read(RESULT, 65536), st.get("last_id")) not in (200, 201):
            return 1
        st["pending"] = False
        save(STATE, json.dumps(st))

    code, d, etag = api("GET", "request.json", etag=st.get("etag"))
    if code in (304, 404):
        return 0
    if code != 200 or not d:
        note("요청을 읽지 못함 http=%s" % code)
        return 1
    st["etag"] = etag
    try:
        q = json.loads(base64.b64decode(d.get("content") or "").decode("utf-8"))
        rid, ts, cmds = q["id"], q["ts"], q["cmds"]
        assert re.match(r"^[0-9A-Za-z_-]{4,40}$", rid) and isinstance(cmds, list)
        age = time.time() - float(ts)
    except Exception as e:
        note("요청 형식이 맞지 않아 무시 %s" % type(e).__name__)
        save(STATE, json.dumps(st))
        return 1
    if rid == st.get("last_id"):
        save(STATE, json.dumps(st))
        return 0
    st["last_id"] = rid                                   # 실행 전에 적는다: 같은 요청을 두 번 실행하지 않는다
    if not -900 <= age <= 86400:
        note("오래된 요청이라 무시 id=%s" % rid)
        save(STATE, json.dumps(st))
        return 0
    save(STATE, json.dumps(st))
    text = execute(rid, cmds)
    save(RESULT, text)
    st["pending"] = True
    save(STATE, json.dumps(st))
    code = upload(text, rid)
    if code in (200, 201):
        st["pending"] = False
        save(STATE, json.dumps(st))
    note("처리 id=%s 요청 %d개 올리기 http=%s" % (rid, len(cmds), code))
    return 0


# ------------------------------------------------------------ 설치 파일이 부르는 것 (요청으로는 못 부른다)
def report(extra):
    """설치 직후 상태를 한 번 올린다."""
    os.makedirs(BOX, exist_ok=True)
    rid = "install-" + datetime.now().strftime("%Y%m%d-%H%M%S")
    text = execute(rid, [["status"], ["token"], ["log", "service"], ["log", "collect"], ["log", "kernel"],
                         ["log", "order"]], extra)
    save(RESULT, text)
    m = re.search(r"^TOKEN (OK|FAIL.*)$", text, re.M)
    print("token=%s" % (m.group(1) if m else "?"))
    a = re.search(r"^ACCOUNT (.*)$", text, re.M)
    print("account=%s" % (a.group(1) if a else "?"))
    print("svc=%s" % svc())
    print("upload=%s" % upload(text, rid))


def set_key():
    """새 모의 앱키 두 줄을 표준입력으로 받아 저장한다. 연결이 안 되면 원래대로 되돌린다."""
    new = [sys.stdin.readline().strip() for _ in KEYS]
    if not all(re.match(r"^[A-Za-z0-9_\-]{20,120}$", x) for x in new):
        print("BAD 형식이 키처럼 보이지 않음 (글자 수 %s)" % "/".join(str(len(x)) for x in new))
        return 2
    raw = read(CONFIG, 65536)
    try:
        c = json.loads(raw)
        assert all(k in c for k in KEYS)
    except Exception:
        print("BAD 설정 파일이 예상과 다름")
        return 2
    save(CONFIG + ".bak." + datetime.now().strftime("%Y%m%d%H%M%S"), raw, 0o600)
    c.update(zip(KEYS, new))
    save(CONFIG, json.dumps(c, ensure_ascii=False), 0o600)
    s = c_token()
    if s.startswith("TOKEN OK"):
        print("SAVED")
        return 0
    why = mask(s.splitlines()[0])                         # 되돌리기 전에 가린다: 새 키도 가려야 한다
    save(CONFIG, raw, 0o600)
    print("REJECTED " + why)
    return 1


if __name__ == "__main__":
    a = sys.argv[1] if len(sys.argv) > 1 else ""
    if a == "":
        sys.exit(poll())
    elif a == "--report":
        report(" ".join(sys.argv[2:]))
    elif a == "--restart":
        print(mask(c_restart()))
    elif a == "--set-key":
        sys.exit(set_key())
    else:
        sys.exit("모르는 옵션")
PYEOF
"$PY" -c 'import ast,sys; ast.parse(open(sys.argv[1], encoding="utf-8").read())' "$AGENT.new" 2>/dev/null \
  || { rm -f "$AGENT.new"; die "내려받은 파일이 깨졌습니다"; }
chmod 755 "$AGENT.new"
mv "$AGENT.new" "$AGENT"
cron_set add
say "      됐습니다"

say "[2/4] 서버를 자꾸 멈추게 하던 자동 업데이트 타이머 끄기"
T=dnf-makecache.timer
WAS=$(systemctl is-enabled $T 2>/dev/null)
if [ "$WAS" = masked ]; then
  say "      이미 꺼져 있었습니다"
else
  sudo -n systemctl disable --now $T >/dev/null 2>&1
  sudo -n systemctl mask $T >/dev/null 2>&1
  if [ "$(systemctl is-enabled $T 2>/dev/null)" = masked ]; then say "      껐습니다"; else say "      끄지 못했습니다 (나머지는 계속합니다)"; fi
fi

say "[3/4] 모의투자 앱키"
KEY=none
if [ -t 0 ]; then
  while read -r -t 0.2 _; do :; done            # 붙여넣기에 딸려 온 빈 줄은 버린다
  say "      앱키가 그대로면 그냥 엔터를 누르세요."
  say "      새로 나왔으면 새 앱키를 붙여넣고 엔터. 화면에는 안 보이는 게 정상입니다."
  printf '      앱키: '
  read -rs AK; say ""
  AK=$(printf %s "$AK" | tr -d '\r\n\t ')
  if [ -n "$AK" ]; then
    say "      ${#AK}글자 받았습니다. 이번에는 시크릿키를 붙여넣고 엔터."
    SK=
    for _ in 1 2 3; do                          # 엔터가 한 번 더 들어와도 다시 물어본다
      printf '      시크릿키: '
      read -rs SK || break; say ""
      SK=$(printf %s "$SK" | tr -d '\r\n\t ')
      [ -n "$SK" ] && break
    done
    say "      ${#SK}글자 받았습니다. 키움에 연결해 봅니다..."
    OUT=$(printf '%s\n%s\n' "$AK" "$SK" | "$PY" "$AGENT" --set-key 2>&1 | tail -1)
    case "$OUT" in
      SAVED*) KEY=saved; say "      새 키로 연결됐습니다. 저장했습니다." ;;
      *) KEY=rejected; say "      새 키로 연결이 안 돼서 원래 키로 되돌렸습니다."; say "      이유: ${OUT#* }" ;;
    esac
    unset AK SK
  else
    say "      그대로 둡니다"
  fi
else
  say "      건너뜁니다"
fi

say "[4/4] 수집기를 다시 켜고 확인합니다. 1~3분 걸립니다..."
RS=$("$PY" "$AGENT" --restart 2>&1)
REP=$("$PY" "$AGENT" --report "installed timer_was=${WAS:-unknown} key=$KEY restart=[$(printf %s "$RS" | tr '\n' ' ')]" 2>&1)
get() { printf '%s\n' "$REP" | sed -n "s/^$1=//p" | head -1; }

say ""
say "=========== 결과 ==========="
case "$(get token)" in OK) say "키움 연결 : 됨" ;; *) say "키움 연결 : 안 됨 - $(get token)" ;; esac
case "$(get svc)" in active) say "수집기    : 켜짐" ;; *) say "수집기    : 안 켜짐 ($(get svc))" ;; esac
case "$(get upload)" in
  200|201) say "우편함    : 됨"; say ""; say "다 됐습니다. 클로드에게 '됐어' 라고만 보내주세요." ;;
  *) say "우편함    : 깃허브에 올리지 못함 ($(get upload))"; say ""; say "이 화면을 캡처해서 클로드에게 보내주세요." ;;
esac
