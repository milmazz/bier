#!/usr/bin/env python3
"""Print a TLC counterexample from a states/*.log file compactly, one block per
state: the action taken, then the processes in model terms.

Usage: python3 scripts/tlc_trace.py states/<MAIN>.<PROP>.log
"""
import re
import sys


class P:
    def __init__(self, s):
        self.s = s
        self.i = 0

    def ws(self):
        while self.i < len(self.s) and self.s[self.i] in " \n\t\r":
            self.i += 1

    def peek(self, t):
        self.ws()
        return self.s.startswith(t, self.i)

    def eat(self, t):
        self.ws()
        assert self.s.startswith(t, self.i), (t, self.s[self.i:self.i + 40])
        self.i += len(t)

    def value(self):
        self.ws()
        c = self.s[self.i]
        if self.s.startswith("<<", self.i):
            self.i += 2
            out = []
            while not self.peek(">>"):
                out.append(self.value())
                if self.peek(","):
                    self.eat(",")
            self.eat(">>")
            return out
        if c == "{":
            self.i += 1
            out = []
            while not self.peek("}"):
                out.append(self.value())
                if self.peek(","):
                    self.eat(",")
            self.eat("}")
            return ("set", out)
        if c == "[":
            self.i += 1
            out = {}
            while not self.peek("]"):
                self.ws()
                m = re.compile(r'"?([A-Za-z0-9_]+)"?').match(self.s, self.i)
                key = m.group(1)
                self.i = m.end()
                self.eat("|->")
                out[key] = self.value()
                if self.peek(","):
                    self.eat(",")
            self.eat("]")
            if len(out) == 1:
                (k, v), = out.items()
                if isinstance(v, dict) and v.get("tag") == "UNIT":
                    return k
                if k[0].isupper() and k not in ("A", "B"):
                    return {"#" + k: v}
            return out
        if c == '"':
            j = self.s.index('"', self.i + 1)
            v = self.s[self.i + 1:j]
            self.i = j + 1
            return v
        m = re.compile(r"-?\d+|TRUE|FALSE").match(self.s, self.i)
        self.i = m.end()
        t = m.group(0)
        return t == "TRUE" if t in ("TRUE", "FALSE") else int(t)


def ev(e):
    return f"{e['table']}{e['cursor']['lsn']}.{e['cursor']['seq']}@{e['epoch']}"


def tagged(v):
    if isinstance(v, dict) and len(v) == 1 and list(v)[0].startswith("#"):
        k = list(v)[0][1:]
        return k, v["#" + k]
    return v, None


def msg(m):
    k, v = tagged(m)
    if k == "WalEvent":
        return "E:" + ev(v)
    return f"{k}" + (f"({v})" if v is not None else "")


def frame(f):
    k, v = tagged(f)
    if k == "EventFrame":
        return f"EF({ev(v['event'])} id@{v['stampedEpoch']})"
    return f"{k}" + (f"({v})" if v is not None else "")


def oldest(o):
    k, v = tagged(o)
    return f"At({v['lsn']}.{v['seq']})" if k == "At" else k


def resume(r):
    k, v = tagged(r)
    return f"{v['cursor']['lsn']}.{v['cursor']['seq']}@{v['epoch']}" if k == "ResumeFrom" else "-"


def show(n, action, st):
    db, b, c = st["db"], st["buffer"], st["consumer"]
    print(f"#{n} {action}")
    print("   db=" + " | ".join(("X" if tx["oversized"] else "") + ",".join(ev(e) for e in tx["events"]) for tx in db["log"]) + f"  epoch {db['epoch']}")
    print(f"   buffer[{'up' if b['alive'] else 'DOWN'} gen{b['generation']} ep{b['epoch']} floor={oldest(b['floor'])} "
          f"ring={sorted(ev(e) for e in b['ring'][1])} oldest={{{', '.join(k + ':' + oldest(v) for k, v in b['oldest'].items())}}} "
          f"inserting={[ev(e) for e in b['inserting']]}]")
    print(f"   consumer[{c['phase']} ep{c['epoch']} next{c['next']} pending={[(p['table'], msg(p['msg'])) for p in c['pending']]}]"
          f"  registry={sorted((r['sub'], r['table']) for r in st['registry'][1])}  feedStopped={st['feedStopped']}  watcher={st['watcher']['phase']}")
    for name, sb in st["subs"].items():
        cl = st["clients"][name]
        print(f"   {name}: sub[{sb['pc']} inc{sb['inc']} tables={sorted(sb['tables'][1])} ep{sb['epoch']} gen{sb['generation']} "
              f"resume={resume(sb['resume'])} todo={sb['todo']} gathered={sorted(ev(e) for e in sb['gathered'][1])} "
              f"replayed={[ev(e) for e in sb['replayed']]} written={sb['written']} mailbox={[msg(m) for m in sb['mailbox']]}]")
        print(f"       client[{'connected' if cl['connected'] else 'disconnected'}{' STOPPED' if cl['stopped'] else ''} "
              f"bootstrapAt={cl['bootstrapAt']}{' needsBootstrap' if cl['needsBootstrap'] else ''} "
              f"received={sorted(ev(e) for e in cl['received'][1])} lastFrame={frame(cl['lastFrame'])} lastId={resume(cl['lastId'])}]")


def main(path):
    text = open(path).read()
    blocks = re.split(r"\n(?=State \d+: )", text)
    for blk in blocks:
        m = re.match(r"State (\d+): <(.*?)>", blk)
        if not m:
            continue
        n, act = m.group(1), m.group(2)
        a = re.search(r"_wal_feed_(\w+?)(?: line|$)", act)
        action = a.group(1) if a else act.split(" ")[0]
        st = {}
        for vm in re.finditer(r"/\\ \w+?_wal_feed_(\w+) = ", blk):
            p = P(blk)
            p.i = vm.end()
            st[vm.group(1)] = p.value()
        if "subs" in st:
            show(n, action, st)


if __name__ == "__main__":
    main(sys.argv[1])
