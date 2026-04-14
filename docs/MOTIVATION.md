# Why this hook exists

## The setup

Sprint 9 of a legal-tech knowledge graph landed a new Spring Data JPA
repository method, `findNearestByEmbeddingAndJurisdiction`. The old method,
`findNearestByEmbedding`, had a subtle bug: when a jurisdiction filter was
present it would return zero rows in practice, even for jurisdictions
known to have data. The fix was obvious — a new method, a new query, a
one-line swap at every call site.

The person writing the fix knew the old method was dangerous, so they did
the honourable thing: they left a JavaDoc comment on it.

```java
/**
 * @deprecated Returns 0 rows in practice when jurisdiction is set.
 *             Use findNearestByEmbeddingAndJurisdiction instead.
 */
public List<Section> findNearestByEmbedding(...) { ... }
```

This is the move every engineer has made a thousand times. The comment is a
promise: *future me, please read this before you use this method*. It is a
warning sign stapled to a trap.

## The bypass

Sprint 12 — three weeks later — a fixer agent was dispatched to repair a
sparse-state recall bug. The agent read the `SearchService`, noticed it was
still calling `findNearestByEmbedding` from four places, and set to work.
It swapped the method name at one call site. It compiled. CI was green. The
agent closed the turn.

The other three call sites stayed on the broken method. The agent simply
did not walk the call graph. Why would it? Its instructions said "fix the
sparse-state bug," not "audit every usage of the repository." The JavaDoc
warning was right there on the old method — but the agent read the new code
top-down, not the old code bottom-up, and never saw it.

## The miss

The integration tests ran. They passed. They had always passed. The
jurisdiction parameter — the exact parameter the fix was about — had **zero
coverage** in the test suite. Not one integration test exercised a query
with a non-null jurisdiction. The CI oracle was a swiss cheese. Green
pipeline, broken production.

The agent declared done. The reviewer skimmed the diff — one repository
method name changed, test suite green, merge. Ship.

## The discovery

Six hours later, a real user clicked the jurisdiction selector on the
website and got empty results. They sent a screenshot. It took another
twenty minutes to reproduce locally, another ten to realise that three
call sites in `SearchService` were still on the broken method, and another
five to fix it. One-line change. Three places.

In between, a *second* agent session — spun up for an unrelated feature —
opened `SearchService.java`, saw the JavaDoc warning on
`findNearestByEmbedding`, and used it anyway. The trap was still armed.

## The real fix

The one-line fix was deleting the deprecated method and forcing every
caller through the new one. Five minutes of work. But the real fix was the
realisation that warning comments are a load-bearing lie. You cannot write
your way out of a trap with a comment. The trap has to be *removed*.

And until every trap is removed, something else needs to catch the drift.
Something deterministic. Something that runs whether the agent wants it to
or not.

That something is this hook. On the Stop event it walks the touched
symbols, enumerates the callers, cross-references the test suite, and
refuses to let the turn end with uncovered drift. It would have printed one
row:

```
| findNearestByEmbeddingAndJurisdiction | 3 non-test callers | 0 test refs | UNCOVERED |
```

...and the turn would have bounced back to the agent with
`{"decision":"block","reason":"..."}`. The agent would have had to either
convert the three callers, write the missing test, or explicitly write
`[no-blast-check]` in the closing message — an auditable opt-out, not a
silent miss.

## The one-line lesson

Comments are promises. Traps are taxes.

Don't write the comment. Remove the trap.

And until you do, run the hook.
