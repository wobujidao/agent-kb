#!/usr/bin/env python3
"""Create/refresh the kb items and triggers on a Zabbix host through the JSON-RPC API.
Idempotent: existing items/triggers (matched by key / description) are updated, not duplicated.

Config (environment):
  ZBX_API_URL      e.g. http://zabbix.example.com/zabbix/api_jsonrpc.php   (required)
  ZBX_TOKEN_FILE   file holding an API token (0600; default ./.zbx_token)
  ZBX_HOST         technical host name as registered in Zabbix (required)
  ZBX_HOSTID       numeric host id (required)
  ZBX_IFACEID      numeric id of the agent interface of that host (required)
Run it from any machine that can reach the API. Alerts need no new action: the triggers are tagged component=kb and
flow through whatever problem action you already have. Test every trigger end to end to the device that should ring."""
import json, os, urllib.request

def need(name):
    v = os.environ.get(name)
    if not v:
        raise SystemExit(f"set {name} (see the docstring)")
    return v

API = need("ZBX_API_URL")
TOK = open(os.environ.get("ZBX_TOKEN_FILE", ".zbx_token")).read().strip()
H = need("ZBX_HOST")
HOSTID, IFACE = need("ZBX_HOSTID"), need("ZBX_IFACEID")

def api(method, params):
    req = urllib.request.Request(API,
        data=json.dumps({"jsonrpc": "2.0", "method": method, "params": params, "id": 1}).encode(),
        headers={"Content-Type": "application/json-rpc", "Authorization": "Bearer " + TOK})
    r = json.load(urllib.request.urlopen(req, timeout=30))
    if 'error' in r: raise SystemExit(f"{method}: {r['error']}")
    return r['result']

TAGS = [{"tag": "component", "value": "kb"}]
ITEMS = [  # key, name, units, delay
    ("kb.state[backup,ok]",    "kb backup: last run ok (1/0)", "", "5m"),
    ("kb.state[backup,okage]", "kb backup: age of last successful backup", "s", "5m"),
    ("kb.state[drill,ok]",     "kb restore drill: last run ok (1/0)", "", "5m"),
    ("kb.state[drill,okage]",  "kb restore drill: age of last successful drill", "s", "5m"),
    ("kb.state[canary,fails]", "kb canary: consecutive failed runs", "", "5m"),
    ("kb.state[canary,age]",   "kb canary: age of last run", "s", "5m"),
    ("kb.state[db,size]",      "kb database size", "B", "1h"),
    ("kb.state[weekly,ok]",    "kb weekly hygiene: last run ok (1/0)", "", "15m"),
    ("kb.state[weekly,okage]", "kb weekly hygiene: age of last successful run", "s", "15m"),
    ("kb.state[inbox,days]",   "kb owner inbox: age of oldest unprocessed message (days, -1 unknown)", "", "15m"),
    ("kb.state[inbox,count]",  "kb owner inbox: unprocessed messages", "", "15m"),
]
FLOAT = {"kb.state[inbox,days]", "kb.state[inbox,count]"}   # may carry -1 (unknown)
TRIGGERS = [  # description, expression, priority (2 warning, 3 average, 4 high)
    ("kb: no successful backup for more than 7 h",
     f"last(/{H}/kb.state[backup,okage])>7h", 3),
    ("kb: no backup data from the kb host for 8 h (dead-man)",
     f"nodata(/{H}/kb.state[backup,okage],8h)=1", 3),
    ("kb: last backup run failed",
     f"last(/{H}/kb.state[backup,ok])=0", 2),
    ("kb: restore drill failed or older than 8 days",
     f"last(/{H}/kb.state[drill,ok])=0 or last(/{H}/kb.state[drill,okage])>8d", 3),
    ("kb: canary failed 2 runs in a row",
     f"last(/{H}/kb.state[canary,fails])>=2", 3),
    ("kb: canary has not run for 3 h",
     f"last(/{H}/kb.state[canary,age])>3h", 2),
    ("kb: weekly hygiene failed or older than 8 days",
     f"last(/{H}/kb.state[weekly,ok])=0 or last(/{H}/kb.state[weekly,okage])>8d", 2),
    ("kb: owner inbox has a message unprocessed for more than 8 days",
     f"last(/{H}/kb.state[inbox,days])>8", 2),
]
COMMENT = "kb (agent knowledge DB). Values come from the status files of the kb ops scripts via kb-zbx.sh."

existing = {i["key_"]: i["itemid"] for i in api("item.get", {"hostids": [HOSTID], "search": {"key_": "kb.state["}, "output": ["key_"]})}
for key, name, units, delay in ITEMS:
    p = {"name": name, "units": units, "delay": delay, "history": "90d", "trends": "365d", "tags": TAGS,
         "description": COMMENT}
    if key in existing:
        api("item.update", dict(p, itemid=existing[key])); print("item updated", existing[key], key)
    else:
        r = api("item.create", dict(p, hostid=HOSTID, key_=key, type=0, value_type=0 if key in FLOAT else 3, interfaceid=IFACE))
        print("item created", r["itemids"][0], key)

trg = {t["description"]: t["triggerid"] for t in api("trigger.get", {"hostids": [HOSTID], "search": {"description": "kb: "}, "startSearch": True, "output": ["description"]})}
for desc, expr, prio in TRIGGERS:
    p = {"expression": expr, "priority": prio, "manual_close": 1, "tags": TAGS, "comments": COMMENT}
    if desc in trg:
        api("trigger.update", dict(p, triggerid=trg[desc])); print("trigger updated", trg[desc], desc)
    else:
        r = api("trigger.create", dict(p, description=desc)); print("trigger created", r["triggerids"][0], desc)
