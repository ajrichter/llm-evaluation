# How DSPy Fits Into LLM Quality Assurance

DSPy (Declarative Self-improving Python) is a framework from Stanford NLP that replaces hand-written prompts with **compiled, optimized LLM programs**. Rather than treating prompt engineering as a craft, DSPy treats it as an optimization problem — and in doing so, it directly addresses the evals, test beds, and guardrails concerns outlined in the [main guide](README.md).

This document explains where DSPy fits across each pillar.

---

## Table of Contents

- [What DSPy Is (in 60 Seconds)](#what-dspy-is-in-60-seconds)
- [DSPy's Core Abstractions](#dspys-core-abstractions)
- [DSPy and Evals](#dspy-and-evals)
- [DSPy and Test Beds](#dspy-and-test-beds)
- [DSPy and Guardrails](#dspy-and-guardrails)
- [Where DSPy Fits in the Quality Stack](#where-dspy-fits-in-the-quality-stack)
- [When to Use DSPy vs. Manual Approaches](#when-to-use-dspy-vs-manual-approaches)
- [Getting Started](#getting-started)

---

## What DSPy Is (in 60 Seconds)

Traditional LLM development:
```
Write prompt string → Test manually → Tweak wording → Repeat
```

DSPy development:
```
Declare what the LLM should do (Signature)
    → Define how to do it (Module)
        → Provide a metric and training data
            → Let an Optimizer find the best prompt/demonstrations automatically
```

The key insight: **if you can evaluate LLM output programmatically, you can optimize prompts algorithmically.** DSPy makes evals the foundation, not an afterthought.

---

## DSPy's Core Abstractions

### Signatures — Declarative I/O Specs

A Signature declares *what* a transformation does, not *how* to prompt for it:

```python
# Instead of writing a 200-word prompt for summarization:
"document -> summary"

# Or with typed fields:
"question, choices: list[str] -> reasoning: str, selection: int"
```

DSPy expands signatures into optimized prompts at compile time.

### Modules — Composable LLM Strategies

Modules wrap a Signature with a reasoning strategy:

| Module | Strategy |
|--------|----------|
| `dspy.Predict` | Direct LLM call |
| `dspy.ChainOfThought` | Step-by-step reasoning before answering |
| `dspy.ReAct` | Reasoning + tool use in an agent loop |
| `dspy.CodeAct` | Code generation + execution with tools |
| `dspy.Refine` | Iterative self-refinement with a reward function |
| `dspy.BestOfN` | Sample N outputs, return the best by reward |

Modules compose — you chain them into pipelines, and each can be optimized independently.

### Optimizers — Algorithmic Prompt Tuning

Instead of hand-tuning prompts, Optimizers search for the best instructions and demonstrations:

| Optimizer | Approach | Best For |
|-----------|----------|----------|
| `BootstrapFewShot` | Generate and validate few-shot examples | Quick prototyping |
| `MIPROv2` | Bayesian search over instructions + demonstrations | Production prompt optimization |
| `GEPA` | Genetic evolution with LLM-driven reflection | Highest quality (outperforms RL by up to 20%) |
| `SIMBA` | Mini-batch introspective analysis of failures | Iterative improvement with failure feedback |
| `BootstrapFinetune` | Build training data from traces, fine-tune weights | When prompt optimization isn't enough |

### Metrics — The Connective Tissue

A metric is a function that scores program output. Everything in DSPy flows from metrics:

```python
def answer_quality(example, prediction, trace=None):
    # Return float for evaluation/optimization
    # Return bool for bootstrapping demonstrations
    correct = example.answer.lower() == prediction.answer.lower()
    return correct
```

---

## DSPy and Evals

DSPy's relationship to evals is foundational: **you cannot compile a DSPy program without an eval metric.** This forces eval-first development.

### What DSPy Provides

**Built-in evaluation utility:**
```python
from dspy.evaluate import Evaluate

evaluator = Evaluate(
    devset=dev_examples,
    num_threads=8,
    display_progress=True,
    display_table=5
)
score = evaluator(my_program, metric=my_metric)
```

**Built-in metrics:**
- `answer_exact_match` — exact string comparison
- `answer_passage_match` — answer found in passage
- `SemanticF1` — LLM-based semantic precision and recall
- `AnswerCompleteness` — fraction of key ideas covered
- `AnswerGroundedness` — whether output is supported by retrieved context

**LLM-as-judge via DSPy programs:** Since metrics are themselves DSPy modules, you can write an AI judge as a small DSPy program — and then *optimize the judge* using a simpler ground-truth metric.

### How This Maps to the Main Guide's Eval Best Practices

| Main Guide Best Practice | DSPy Implementation |
|--------------------------|---------------------|
| Start with evals before prompts | Required — can't compile without a metric |
| Use real production data | Load production samples as `dspy.Example` objects |
| Version eval datasets | Store datasets in version control, reference by path |
| Automate evals in CI/CD | `dspy.Evaluate` returns a numeric score; threshold it in CI |
| LLM-as-judge with rubrics | Write a DSPy `ChainOfThought` judge module with a rubric signature |
| Set quality gates | Compare `evaluator()` score against a threshold before deploying |

### Best Practices for Evals in DSPy

- **Split data 20/80 (train/validation).** DSPy prompt optimizers can overfit small training sets, so weight toward validation.
- **Use `SemanticF1` for open-ended generation.** Exact match is too brittle for free-form text; semantic metrics capture meaning.
- **Write composite metrics.** Combine correctness, groundedness, and format compliance into a single weighted score:
  ```python
  def composite_metric(example, pred, trace=None):
      correct = dspy.evaluate.answer_exact_match(example, pred)
      grounded = AnswerGroundedness()(context=pred.context, answer=pred.answer).score
      return 0.6 * correct + 0.4 * grounded
  ```
- **Track eval scores across optimizer runs.** Use MLflow integration (DSPy 3.0+) to log metrics, optimizer configs, and compiled programs for comparison.

---

## DSPy and Test Beds

DSPy eliminates several test bed pain points by making experiments fully specified and reproducible.

### Why DSPy Improves Reproducibility

A DSPy experiment is defined by:
```
Program (code) + Optimizer (algorithm) + Dataset (examples) + Metric (scoring function)
```

Change any one variable and you get a different, trackable result. This is a strict improvement over "I tweaked the prompt and it seemed better."

From the DSPy paper:
> The goal is to shift from underspecified questions like "how do different LMs compare on GSM8K" toward "how they compare on GSM8K **with program P when compiled with strategy S**", which is a well-defined and reproducible run.

### How This Maps to the Main Guide's Test Bed Best Practices

| Main Guide Best Practice | DSPy Implementation |
|--------------------------|---------------------|
| Pin every variable | Program + optimizer + data + metric = fully specified experiment |
| Store full request/response pairs | DSPy traces capture every intermediate LLM call |
| A/B test one variable | Change only the optimizer or only the signature; rerun |
| Prompt versioning | `program.save("v1.2.3.json")` / `program.load("v1.2.3.json")` |
| Statistical significance | Run `Evaluate` on a held-out set large enough for statistical tests |
| Environment tiers (dev → staging → prod) | Dev: small eval subset + fast optimizer; Staging: full eval suite; Prod: compiled program serving |

### Best Practices for Test Beds in DSPy

- **Save compiled programs as JSON.** `program.save()` produces a human-readable file containing all optimized parameters — inspectable, diffable, and version-controllable.
- **Use MLflow for experiment tracking.** DSPy 3.0+ integrates natively with MLflow 3.0 for tracing, optimizer tracking, and deployment.
- **Compare optimizers head-to-head.** Run `MIPROv2` and `GEPA` on the same program/data/metric and compare. Different optimizers suit different tasks.
- **Freeze retrieval context for generation tests.** When testing a RAG pipeline, snapshot the retrieved documents so you isolate generation quality from retrieval quality — same principle as the main guide, but implemented by caching `dspy.Retrieve` results.
- **Benchmark against a handwritten prompt baseline.** DSPy's signature test suites ensure that compiled programs outperform naive prompts. If they don't, it indicates a configuration issue.

---

## DSPy and Guardrails

DSPy's guardrail approach has evolved significantly. The original `dspy.Assert` / `dspy.Suggest` system (LM Assertions) is now deprecated in favor of reward-function-based refinement.

### Current Guardrail Mechanisms

#### `dspy.BestOfN` — Rejection Sampling

Run the module N times and return the output with the highest reward:

```python
import dspy

qa = dspy.ChainOfThought("question -> answer")

def format_check(args, pred):
    """Reward function: 1.0 if answer is a single word, 0.0 otherwise."""
    return 1.0 if len(pred.answer.split()) == 1 else 0.0

best = dspy.BestOfN(module=qa, N=5, reward_fn=format_check, threshold=1.0)
result = best(question="What is the capital of Belgium?")
```

#### `dspy.Refine` — Iterative Self-Correction

Extends BestOfN with automatic feedback generation between attempts:

```python
refine = dspy.Refine(
    module=qa,
    N=3,
    reward_fn=format_check,
    threshold=1.0
)
# On failure: generates feedback about what went wrong,
# injects it as hints for the next attempt
result = refine(question="What is the capital of Belgium?")
```

### How This Maps to the Main Guide's Guardrail Best Practices

| Main Guide Best Practice | DSPy Implementation |
|--------------------------|---------------------|
| Schema validation | Signatures with typed outputs + Adapters (`JSONAdapter`, `XMLAdapter`) |
| Retry logic with backoff | `dspy.Refine` with N attempts and reward threshold |
| Confidence gating | `dspy.BestOfN` returns highest-scoring output; threshold rejects low-confidence results |
| Fail safely | Refine exhausts N attempts then returns best available output (graceful degradation) |
| Keep guardrails independent from the LLM | Reward functions are deterministic Python code, not LLM calls |
| Defense in depth | Compose: typed signatures (format) → Refine (semantic) → external validators (safety) |
| Content safety filter | Write a reward function that calls an external moderation API |
| Hallucination detection | Use `AnswerGroundedness` metric as a reward function in Refine |

### Best Practices for Guardrails in DSPy

- **Use typed Signatures for structural guardrails.** `dspy.Signature("question -> answer: int")` enforces type at the adapter level before your code even sees the output.
- **Compose Refine with external validators.** The reward function can call any Python code — schema validators, regex checks, moderation APIs, entailment models:
  ```python
  def guardrail_reward(args, pred):
      score = 1.0
      if not schema_valid(pred.output):
          score -= 0.5
      if not safety_check(pred.output):
          score = 0.0  # Hard veto
      if not grounded_in_context(pred.output, args.context):
          score -= 0.3
      return max(score, 0.0)
  ```
- **Set N conservatively.** Each retry costs a full LLM call. N=3 is a reasonable default; N>5 rarely helps and increases latency/cost.
- **Layer DSPy guardrails with external guardrails.** DSPy handles generation-time constraints. You still need input validation, PII redaction, and safety filtering at the application layer (see the main guide's guardrail pipeline).

### Deprecated: Assert / Suggest

The original `dspy.Assert` and `dspy.Suggest` primitives used boolean constraints with backtracking:

```python
# DEPRECATED — do not use in new code
dspy.Assert(len(prediction.answer.split()) == 1, "Answer must be a single word")
dspy.Suggest(prediction.answer.istitle(), "Answer should be title-cased")
```

These are replaced by `Refine` and `BestOfN` which use numeric reward functions instead of boolean checks, providing more flexible and composable quality enforcement.

---

## Where DSPy Fits in the Quality Stack

DSPy does not replace the full quality assurance stack — it **occupies the prompt engineering and compilation layer** and strengthens connections to evals and guardrails:

```
┌──────────────────────────────────────────────────────────────────┐
│                    QUALITY ASSURANCE STACK                        │
│                                                                  │
│  ┌────────────────────────────────────────────────────────────┐  │
│  │  Application Layer                                         │  │
│  │  Input validation, PII redaction, rate limiting            │  │
│  │  (NOT handled by DSPy — use standard guardrails)           │  │
│  └────────────────────────────────────────────────────────────┘  │
│                          │                                       │
│  ┌────────────────────────────────────────────────────────────┐  │
│  │  DSPy Layer                                      ◀── HERE  │  │
│  │                                                            │  │
│  │  Signatures ──▶ Modules ──▶ Optimizer ──▶ Compiled Program │  │
│  │       │              │           │              │          │  │
│  │   Type safety    Refine /    Requires       Versioned,    │  │
│  │   via adapters   BestOfN     a metric       reproducible  │  │
│  │                  guardrails  (= eval)       artifact       │  │
│  └────────────────────────────────────────────────────────────┘  │
│                          │                                       │
│  ┌────────────────────────────────────────────────────────────┐  │
│  │  Evaluation Layer                                          │  │
│  │  dspy.Evaluate + custom metrics + CI quality gates         │  │
│  │  (DSPy provides tooling, you define criteria)              │  │
│  └────────────────────────────────────────────────────────────┘  │
│                          │                                       │
│  ┌────────────────────────────────────────────────────────────┐  │
│  │  Output Guardrails Layer                                   │  │
│  │  Content safety, factual cross-check, external validators  │  │
│  │  (Use standard guardrails + DSPy reward fns for coupling)  │  │
│  └────────────────────────────────────────────────────────────┘  │
│                          │                                       │
│  ┌────────────────────────────────────────────────────────────┐  │
│  │  Monitoring Layer                                          │  │
│  │  Production logging, alerting, drift detection             │  │
│  │  (MLflow integration for DSPy; standard observability)     │  │
│  └────────────────────────────────────────────────────────────┘  │
│                                                                  │
└──────────────────────────────────────────────────────────────────┘
```

---

## When to Use DSPy vs. Manual Approaches

| Scenario | Recommendation |
|----------|---------------|
| Single, simple prompt with stable behavior | Manual prompt engineering is fine |
| Multi-step pipeline with several LLM calls | DSPy — optimizes each step jointly |
| Frequent model upgrades | DSPy — recompile against new model instead of re-engineering prompts |
| You have a clear metric but can't get the prompt right | DSPy — let an optimizer search the space |
| You need maximum transparency over exact prompt wording | Manual — DSPy's compiled prompts can be opaque |
| Rapid prototyping with uncertain requirements | Manual first, then port to DSPy once metrics stabilize |
| RAG pipeline with retrieval + generation | DSPy — optimizes retrieval and generation jointly |
| Agentic workflows with tool use | DSPy — `ReAct` / `CodeAct` modules with MCP integration |

### Key Trade-offs

**Advantages of DSPy:**
- Eliminates prompt brittleness — prompts are compiled, not hand-crafted
- Forces eval-first development — can't optimize without a metric
- Reproducible experiments — program + optimizer + data + metric = defined run
- Model-agnostic — recompile the same program for a different model
- Composable guardrails via reward functions

**Limitations:**
- Learning curve — requires understanding signatures, modules, and optimizers
- Compilation cost — optimizer runs consume many LLM calls (budget accordingly)
- Compiled prompts can be harder to interpret than hand-written ones
- Not all tasks benefit — simple, stable prompts don't need optimization
- You still need application-layer guardrails (input validation, safety filtering, monitoring)

---

## Getting Started

### Installation

```bash
pip install dspy
```

### Minimal Example: Eval-Driven Development

```python
import dspy

# 1. Configure the LLM
lm = dspy.LM("openai/gpt-4o-mini", temperature=0.7)
dspy.configure(lm=lm)

# 2. Define your program
class QASystem(dspy.Module):
    def __init__(self):
        self.answer = dspy.ChainOfThought("context, question -> answer")

    def forward(self, context, question):
        return self.answer(context=context, question=question)

# 3. Define your metric (= eval)
def qa_metric(example, pred, trace=None):
    return dspy.evaluate.answer_exact_match(example, pred)

# 4. Load data
trainset = [dspy.Example(context="...", question="...", answer="...").with_inputs("context", "question")]
devset = [...]

# 5. Compile (optimize)
optimizer = dspy.MIPROv2(metric=qa_metric, auto="medium")
compiled_qa = optimizer.compile(QASystem(), trainset=trainset)

# 6. Evaluate
evaluator = dspy.Evaluate(devset=devset, num_threads=4)
score = evaluator(compiled_qa, metric=qa_metric)
print(f"Score: {score}")

# 7. Save compiled program
compiled_qa.save("qa_system_v1.0.0.json")
```

### Adding Guardrails

```python
# Wrap with Refine for runtime quality enforcement
def quality_reward(args, pred):
    grounded = check_groundedness(pred.answer, args.context)
    formatted = check_format(pred.answer)
    return 0.7 * grounded + 0.3 * formatted

safe_qa = dspy.Refine(module=compiled_qa, N=3, reward_fn=quality_reward, threshold=0.8)
```

### Further Resources

- [DSPy Documentation](https://dspy.ai/)
- [DSPy GitHub](https://github.com/stanfordnlp/dspy)
- [DSPy Tutorials](https://dspy.ai/tutorials/)
- [DSPy Paper (arXiv:2310.03714)](https://arxiv.org/abs/2310.03714)
- [LM Assertions Paper (arXiv:2312.13382)](https://arxiv.org/abs/2312.13382)
- [GEPA Optimizer](https://github.com/gepa-ai/gepa)
- [MLflow + DSPy Integration](https://dspy.ai/tutorials/mlflow/)
