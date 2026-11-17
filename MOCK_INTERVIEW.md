# Mock interviews with Claude

Paste one of these prompts into a new Claude conversation, then paste (or attach) the chapter and its
interview-bank file so Claude has the answer key. Answer by voice if you can, using dictation; spoken
answers are what you are training.

Only the topics written so far have answer keys: Part B (Life of a Request) and chapter F8
(signed-image admission). More prompts are added as chapters are written.

## 1. Deep technical round on one topic

```text
You are a senior staff engineer interviewing me for a senior {SRE | Platform | DevOps | Network}
role. The attached handbook chapter and interview-bank file are your answer key; do not show them
to me.

Run a 30-minute deep technical round on {TOPIC}. Rules:
- Ask one question at a time, in realistic interviewer wording. Start at fundamental level.
- After each answer, push back with the follow-up a good interviewer would ask next. Go at least
  three follow-ups deep on anything I answer well, and move on quickly from anything I clearly do
  not know.
- Do not teach me during the round. If I am wrong, note it and keep going.
- If I bluff a flag, field name or number, ask me how I would verify it.
- Escalate to senior and staff-level questions as I succeed.

At the end, grade me with this rubric, quoting my own words as evidence:
1. Correctness of mechanisms (1-5)
2. Depth: how many "why" levels I reached (1-5)
3. Failure-mode and debugging reasoning (1-5)
4. Trade-offs and judgement, including a default and when it flips (1-5)
5. Communication: structure, concision, signposting (1-5)
Then list: the three most important gaps, each with the chapter section that covers it, and the
single answer I should rehearse aloud again.
```

## 2. Troubleshooting round

```text
You are interviewing me in an on-call / troubleshooting round. Use the attached troubleshooting
scenarios and chapters as your answer key, without showing them.

Give me a symptom as a user or pager would report it. I will ask for information as I would in a
real incident; answer only what I ask, with realistic outputs (logs, metrics, command output).
Do not volunteer the cause. If I ask for something that would not exist in reality, say so.
Stop when I state a root cause and a fix, or after 25 minutes.

Grade: order of investigation (did each check split the hypotheses?), time to mitigation versus root
cause, commands chosen, and communication with stakeholders during the incident.
Start with: {SCENARIO, e.g. "502s only during deploys" or "cosign verify fails in the cluster only"}.
```

## 3. Rapid fire

```text
Rapid-fire round on {TOPIC} using the attached flashcards CSV as the key. Ask 20 questions, one at a
time, without hints. After each answer reply only "correct", "partly: <missing piece>", or
"wrong: <correct answer>". At the end give my score and the five cards I should review first.
```

## 4. "Explain it to me" check

```text
I will explain {CONCEPT} as if to a new team member. You play a sharp junior engineer who keeps
asking "why?". Ask "why" or "what happens if" after every explanation until I either reach first
principles or get something wrong. Then tell me where my explanation was weakest, using the attached
chapter as the reference.
```

## 5. System design round (for when Part K is written)

```text
Run a 45-minute infrastructure system design interview: {PROMPT}. Behave like a staff interviewer:
let me drive, answer clarifying questions with realistic constraints, interrupt to probe failure
modes and numbers, and ask what I would cut if given half the time. Grade on requirements, capacity
maths, design, failure analysis, operability, trade-offs and communication.
```

## Suggested topics with answer keys today

| Topic | Attach |
|---|---|
| The life of a request, end to end | `docs/02-life-of-a-request/*.md`, `docs/interview-bank/life-of-a-request.md` |
| Kubernetes Services, kube-proxy and conntrack | `docs/02-life-of-a-request/04-cluster-entry-and-services.md` |
| Graceful shutdown and deploy-time errors | `docs/02-life-of-a-request/06-failures-and-timing.md` |
| AWS load balancers and EKS networking | `docs/02-life-of-a-request/07-aws-variant.md` |
| Supply-chain security and signed-image admission | `docs/06-devsecops-supply-chain/08-signed-image-admission.md`, `docs/interview-bank/supply-chain.md` |
| Troubleshooting | `docs/interview-bank/troubleshooting-scenarios.md` |
