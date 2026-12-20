# N3 Handling questions you do not know; thinking aloud

**Reading time:** 15 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** none.

**Progress**

- [ ] I can say "I don't know" and then reason towards an answer without bluffing
- [ ] I narrate my approach before coding or designing, and check in with the interviewer
- [ ] I practised three unknown questions aloud with a timer

## Why this exists

Every loop reaches something you do not know. What is scored then is how you reason and whether you can be trusted.
Bluffing a flag, a field name or a number is the worst response: the interviewer usually knows, and the rest of your
answers lose credit (practice). This handbook's own rule matches the interview one: never fabricate flags, fields,
metrics or output; label what you have not verified.

## Mental model

```text
 unknown question   1 say what you know and where it stops
                    2 reason from first principles out loud ("it must store X, so...")
                    3 say how you would find out or verify (docs, a command, a test)
                    4 give your best answer, labelled as reasoning
 thinking aloud     clarify -> approaches with trade-offs -> agree -> build while narrating -> test
                    (Tech Interview Handbook's coding guidance)
```

## How it actually works

### The four moves (template)

> "I haven't used [X] directly. What I know is [related fact]. From that, I'd expect [reasoning]. To check, I'd [read
> the documentation for / run / test]. So my best answer is [answer], and I'd verify it before relying on it."

The [mock interview prompts](../mock-interview-prompts.md) tell the mock interviewer to ask how you
would verify any flag or number you state ([N6](06-mock-interviews.md)). Practise exactly that.

### Thinking aloud in coding and design (documentation, practice)

The Tech Interview Handbook's coding guidance:

- Ask at least two or three clarifying questions; paraphrase the problem back.
- Explain a few approaches at a high level with their trade-offs, as if the interviewer were a colleague.
- State the time and space complexity, and agree on the approach before coding.
- Code while explaining what you are doing.
- Do not start coding before the interviewer agrees.

The same applies to system design ([K0](../11-system-design/00-method-and-rubric.md)): restate, state assumptions,
check in at each phase.

### When you are stuck (practice)

Say what you are stuck on. Try a smaller case, an example or a brute-force version. Ask a targeted question ("Can I
assume the input fits in memory?"). Interviewers often help candidates who show their reasoning; they cannot help
silence.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Interviewer goes quiet after a confident claim | A bluff they recognised | Label uncertainty; say how you'd verify |
| Long silence | Thinking without speaking | Narrate, even partial ideas |
| Wrong problem solved | No clarifying questions | Paraphrase and ask 2-3 questions first |
| Interviewer keeps redirecting | Not checking in | Agree the approach before building |

## Self-check

1. What are the four moves for a question you don't know?
2. What should you do before writing any code?

<details markdown="1"><summary>Answers</summary>

1. Say what you know, reason from first principles aloud, say how you'd verify, give a labelled best answer.
2. Clarify, explain approaches and trade-offs, state complexity, and get agreement.

</details>

## Sources

- Tech Interview Handbook: coding interview cheatsheet (clarify, approaches and trade-offs, complexity, code while
  talking). <https://www.techinterviewhandbook.org/coding-interview-cheatsheet/>
- Handbook: [the mock interview prompts](../mock-interview-prompts.md); [K0](../11-system-design/00-method-and-rubric.md).
