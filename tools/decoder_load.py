"""Measures an engine that serves many conversations at once.

    decoder_load.py engine [load options] -- ENGINE --model MODEL.gguf --serve --parallel 32 [more]
    decoder_load.py http ADDRESS [--name MODEL] [--key-from VARIABLE] [load options]

`engine` starts tools/decoder_engine.sig with these arguments and talks to it on
standard input and output; what it says on standard error (--times) comes
through. `http` sends the same load to an address that speaks as OpenAI's does
(ADDRESS/chat/completions, with a stream), so that vLLM can be measured alike.

  --chats N        conversations at the same time (8)
  --turns N        requests of each, every one with all that was said before (1)
  --prompt N       words of the first message of each (200)
  --more N         words that each later turn adds (50)
  --asks FILE      in place of made-up words: a JSON list of questions; each
                   conversation takes the next one, and the ones after it for
                   its later turns
  --shared N       words that all conversations begin with (0)
  --answer N       tokens of an answer, at most (128)
  --every S        seconds between the starts of two conversations (0)
  --temperature X  (0)
  --accounts N     the conversations belong to so many (1); engine only
  --alone          asks everything again, one after the other, and compares.
                   Rounding may tell them apart where two words are as likely:
                   the place of the first difference is printed
  --seed N         of the text (1)

Prompts are made of short words, most of them one token. The tokens that are
counted are those the engine or the server names; a gap is the time between two
pieces of text of an answer, and one piece may have more than one token.
More conversations than the engine's --parallel are refused by it.
Answers that end early make the load lighter: compare the tokens that are
printed too, not only those a second. For vLLM add --ignore-eos.
"""
import argparse, json, os, queue, random, subprocess, sys, threading, time, urllib.parse, http.client

WORDS = ("the of and to in is you that it he was for on are as with his they at be this have from or one had by word "
         "but not what all were we when your can said there use an each which she do how their if will up other about "
         "out many then them these so some her would make like him into time has look two more write go see number no "
         "way could people my than first water been call who oil its now find long down day did get come made may part").split()


class Answer:
    def __init__(s):
        s.text, s.thought, s.times, s.start = [], [], [], time.perf_counter()
        s.prompt = s.tokens = s.reused = 0
        s.reason, s.wrong = None, None

    def piece(s, text, thought=False):
        if text:
            (s.thought if thought else s.text).append(text)
            s.times.append(time.perf_counter())

    @property
    def words(s):
        """The answer alone: the thinking is not sent back."""
        return "".join(s.text)

    @property
    def all(s):
        return "".join(s.thought) + "\n" + "".join(s.text)


class Engine:
    """One process; a thread hands each line to the request it belongs to."""

    def __init__(s, command, o):
        s.o = o
        s.p = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        s.lock, s.waiting, s.next, s.gone = threading.Lock(), {}, 1, None
        while True:
            line = s.p.stdout.readline()
            if not line:
                sys.exit("the engine ended before it was ready")
            event = json.loads(line)
            if event.get("ev") == "error":
                sys.exit("the engine: " + str(event.get("message")))
            if event.get("ev") == "ready":
                s.ready = event
                break
        for note in event.get("notes") or []:
            print("note:", note.get("code"), note.get("value"), note.get("reason"))
        threading.Thread(target=s.listen, daemon=True).start()

    def listen(s):
        for line in s.p.stdout:
            event = json.loads(line)
            with s.lock:
                q = s.waiting.get(event.get("id"))
            if q:
                q.put(event)
            elif event.get("ev") == "error":
                print("the engine:", event.get("message"), file=sys.stderr)
        with s.lock:
            s.gone = "the engine ended"
            for q in s.waiting.values():
                q.put({"ev": "error", "message": s.gone})

    def ask(s, messages, chat):
        a, q = Answer(), queue.Queue()
        request = {"op": "generate", "messages": messages, "max_tokens": s.o.answer,
                   "temperature": s.o.temperature, "seed": s.o.seed + chat}
        if s.o.accounts > 1:
            request["account"] = "account %d" % (chat % s.o.accounts)
        with s.lock:
            if s.gone:
                a.wrong = s.gone
                return a
            request["id"], s.next = s.next, s.next + 1
            s.waiting[request["id"]] = q
            s.p.stdin.write(json.dumps(request).encode() + b"\n")
            s.p.stdin.flush()
        while True:
            e = q.get()
            kind = e.get("ev")
            if kind == "delta":
                a.piece(e["text"], e.get("channel") == "reasoning")
            elif kind == "done":
                a.prompt, a.tokens, a.reused, a.reason = e["prompt_tokens"], e["output_tokens"], e.get("reused_tokens", 0), e["reason"]
                break
            elif kind == "error":
                a.wrong = e.get("message")
                break
        with s.lock:
            del s.waiting[request["id"]]
        return a

    def close(s):
        with s.lock:
            if not s.gone:
                s.p.stdin.write(b'{"op":"quit"}\n')
                s.p.stdin.flush()
        try:
            s.p.wait(30)
        except subprocess.TimeoutExpired:
            s.p.kill()


class Http:
    def __init__(s, address, o):
        s.o, s.at = o, urllib.parse.urlsplit(address.rstrip("/"))
        s.head = {"Content-Type": "application/json"}
        if o.key_from:
            s.head["Authorization"] = "Bearer " + os.environ[o.key_from]
        if not o.name:
            c = s.connect()
            c.request("GET", s.at.path + "/models", headers=s.head)
            o.name = json.loads(c.getresponse().read())["data"][0]["id"]
            c.close()

    def connect(s):
        kind = http.client.HTTPSConnection if s.at.scheme == "https" else http.client.HTTPConnection
        return kind(s.at.netloc, timeout=3600)

    def ask(s, messages, chat):
        body = {"model": s.o.name, "messages": messages, "max_tokens": s.o.answer, "temperature": s.o.temperature,
                "seed": s.o.seed + chat, "stream": True, "stream_options": {"include_usage": True}}
        if s.o.ignore_eos:
            body["ignore_eos"] = True
        a = Answer()
        try:
            c = s.connect()
            c.request("POST", s.at.path + "/chat/completions", json.dumps(body), s.head)
            r = c.getresponse()
            if r.status != 200:
                a.wrong = "%d %s" % (r.status, r.read(300).decode("utf8", "replace"))
                return a
            for line in r:
                if not line.startswith(b"data:"):
                    continue
                line = line[5:].strip()
                if line == b"[DONE]":
                    break
                e = json.loads(line)
                if e.get("error"):
                    a.wrong = str(e["error"])
                    break
                for choice in e.get("choices") or []:
                    d = choice.get("delta") or {}
                    a.piece(d.get("reasoning_content") or d.get("reasoning"), True)
                    a.piece(d.get("content"))
                    a.reason = choice.get("finish_reason") or a.reason
                if e.get("usage"):
                    u = e["usage"]
                    a.prompt, a.tokens = u.get("prompt_tokens", 0), u.get("completion_tokens", 0)
                    a.reused = (u.get("prompt_tokens_details") or {}).get("cached_tokens") or 0
            c.close()
        except (OSError, http.client.HTTPException, ValueError) as err:
            a.wrong = str(err)
        return a

    def close(s):
        pass


def some(r, n):
    return " ".join(r.choice(WORDS) for _ in range(n))


def percentile(values, p):
    values = sorted(values)
    return values[min(len(values) - 1, int(p * len(values)))] if values else float("nan")


def talk(other, o, chat, shared, first, done, asked):
    """One conversation; `asked` gets its messages before each answer."""
    if first is not None:
        time.sleep(max(0, first + chat * o.every - time.perf_counter()))
    r = random.Random(o.seed * 1000 + chat)
    messages = []
    for turn in range(o.turns):
        text = ((shared + " ") if turn == 0 and shared else "") + some(r, o.more if turn else o.prompt)
        text += "\nGo on with a long story made of such words."
        if o.asks:
            text = o.asks[(chat + turn * o.chats) % len(o.asks)]
        messages.append({"role": "user", "content": text})
        asked[chat, turn] = [dict(m) for m in messages]
        a = other.ask(messages, chat)
        done[chat, turn] = a
        if a.wrong:
            return
        messages.append({"role": "assistant", "content": a.words})


def report(o, done, seconds):
    good = [a for a in done.values() if not a.wrong]
    for (chat, turn), a in sorted(done.items()):
        if a.wrong:
            print("conversation %d, turn %d: %s" % (chat, turn, a.wrong))
    if not good:
        print("no answer")
        return
    out, read, kept = (sum(getattr(a, x) for a in good) for x in ("tokens", "prompt", "reused"))
    first = [1e3 * (a.times[0] - a.start) for a in good if a.times]
    gaps = [1e3 * (y - x) for a in good for x, y in zip(a.times, a.times[1:])]
    print("%d answers in %.2f s: %d tokens written, %d of prompts, %d of these reused" % (len(good), seconds, out, read, kept))
    print("tokens a second: %.1f written, %.1f with the prompts" % (out / seconds, (out + read) / seconds))
    print("first token, ms: p50 %.0f, p95 %.0f" % (percentile(first, .5), percentile(first, .95)))
    print("gaps, ms:        p50 %.1f, p95 %.1f, longest %.1f" % (percentile(gaps, .5), percentile(gaps, .95), max(gaps, default=float("nan"))))


def main():
    line, command = sys.argv[1:], []
    if "--" in line:
        line, command = line[:line.index("--")], line[line.index("--") + 1:]
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("way", choices=("engine", "http"))
    p.add_argument("address", nargs="?")
    for name, kind, usual in (("chats", int, 8), ("turns", int, 1), ("prompt", int, 200), ("more", int, 50), ("shared", int, 0), ("answer", int, 128),
                              ("every", float, 0), ("temperature", float, 0), ("accounts", int, 1), ("seed", int, 1), ("name", str, ""), ("asks", str, ""), ("key-from", str, "")):
        p.add_argument("--" + name, type=kind, default=usual)
    p.add_argument("--alone", action="store_true")
    p.add_argument("--ignore-eos", action="store_true")
    o = p.parse_args(line)
    if o.asks:
        with open(o.asks, encoding="utf8") as f:
            o.asks = json.load(f)
    if o.way == "engine" and not command:
        p.error("the engine and its arguments come after --")
    if o.way == "http" and not o.address:
        p.error("http needs an address")
    if min(o.chats, o.turns, o.prompt, o.answer, o.accounts) < 1:
        p.error("these numbers are at least 1")
    other = Engine(command, o) if o.way == "engine" else Http(o.address, o)
    try:
        if o.way == "engine" and o.chats > other.ready.get("parallel", 1):
            print("note: the engine writes only %d answers at once" % other.ready.get("parallel", 1))
        shared = some(random.Random(o.seed), o.shared)
        done, asked, start = {}, {}, time.perf_counter()
        threads = [threading.Thread(target=talk, args=(other, o, i, shared, start, done, asked)) for i in range(o.chats)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        report(o, done, time.perf_counter() - start)
        bad = any(a.wrong for a in done.values())
        if o.alone:
            same = 0
            for (chat, turn), a in sorted(done.items()):
                if a.wrong:
                    continue
                b = other.ask(asked[chat, turn], chat)
                if b.wrong:
                    print("alone, conversation %d, turn %d: %s" % (chat, turn, b.wrong))
                    bad = True
                elif a.all == b.all:
                    same += 1
                else:
                    at = next((i for i, (x, y) in enumerate(zip(a.all, b.all)) if x != y), min(len(a.all), len(b.all)))
                    print("conversation %d, turn %d differs from letter %d of %d on" % (chat, turn, at, len(b.all)))
            print("%d of %d answers are the same alone" % (same, len(done)))
        return 1 if bad else 0
    finally:
        other.close()


if __name__ == "__main__":
    sys.exit(main())
