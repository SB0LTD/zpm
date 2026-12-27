"""A decision model that was taught here answers in the decision engine as in transformers:

    python tools/decide_trained_test.py DECISION_ENGINE MODEL.gguf BASE_FOLDER RESULT_FOLDER [more of the engine's arguments]

MODEL.gguf: the export of RESULT_FOLDER (a run of train_engine_test.py decide) over BASE_FOLDER.
Texts of the same kind as it learned from, about things it never saw. Ends with PASS or FAIL.
"""
import json, os, subprocess, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import train_decide_reference as anew

engine, file, base, result = sys.argv[1:5]
team = dict(type="choice", instructions="Which team answers?", criteria=dict(sales=None, support="Something is broken", billing="Money and invoices"))
broken = dict(type="noul", instructions="Is something broken?")
soon = dict(type="score", instructions="How soon must it be done?", criteria=["it can wait", "this week", "today"])
ways = [("How much would a {} for my house in {} cost?", "sales", 0), ("The {} that came to {} yesterday has a crack in it.", "support", 2), ("The invoice for the {} in {} has a wrong address.", "billing", 1)]
rows = [(w[0].format(x, y), w) for x, y in (("table", "Madrid"), ("bicycle", "Tokyo"), ("bell", "Rome")) for w in ways]
template = open(os.path.join(result, "additional_chat_templates", "systemone.jinja"), encoding="utf8").read()
after = anew.Answers(base, result)
heat = json.load(open(os.path.join(result, "sbai-decision.json")))["temperature"]
p = subprocess.Popen([engine, "--model", file, *sys.argv[5:]], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, encoding="utf8")
def hear():
    while (e := json.loads(p.stdout.readline()))["ev"] == "loading": pass
    return e
print(hear())
worst, right, n = 0, 0, 0
for state, w in rows:
    p.stdin.write(json.dumps({"id": 1, "body": {"state": state, "questions": {"team": team, "broken": broken, "soon": soon}}}) + "\n"); p.stdin.flush()
    a = hear()["answers"]
    for name, q, want in ("team", team, w[1]), ("broken", broken, w[1] == "support"), ("soon", soon, w[2]):
        there = after(template, q | dict(state=state), heat[q["type"]])
        here = [a[name]["noul"]] if name == "broken" else list(a[name]["probabilities"].values())
        there = [there[anew.place(q, True)]] if name == "broken" else there
        off = max(abs(x - y) for x, y in zip(here, there, strict=True)); worst = max(worst, off); n += 1
        print(f"{name:7}{off:.4f}  here", *(f"{x:.4f}" for x in here), " there", *(f"{x:.4f}" for x in there))
        right += (here[0] > .5) == want if name == "broken" else here.index(max(here)) == anew.place(q, want)
p.stdin.write('{"op":"quit"}\n'); p.stdin.flush(); p.wait(30)
print(f"{n} questions: {right} right, at most {worst:.4f} from transformers")
print("PASS" if n == 27 and worst < 0.02 and right >= 24 else "FAIL")
