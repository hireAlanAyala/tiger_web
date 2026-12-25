# Agents should decide less

You asked an agent to add refunds. It built a service layer, a cache and an event bus. The code is clean. The tests pass.

A customer was just refunded twice.

An agent's effort belongs in your business rules. Most of it goes into architecture nobody asked for.

## Architecture is a distraction

Every agent starts by inventing one. The next session can't see it, so it invents another on top.

None of it is why the software exists. A refund can't be more than the payment. A seat can't be sold twice. Those rules are the software, and they get whatever attention is left.

## A better model won't fix it

A smarter agent invents a better-looking architecture. It still can't know when your refunds close, because you never said and it never asked.

A style guide won't fix it either. A style guide is a request. A build that refuses is a rule.

## Hide the plumbing

Decide the architecture once. Enforce it in the build. Make it so predictable that nobody needs to look.

Every feature then reads the same way: what came in, what was read, what was decided, what was saved.

Now code reads as a set of business rules. You open a file and see when a refund is allowed. A wrong rule has nowhere to hide.

## Prove the business

Ninety-five percent of an agent's effort should go into business rules, written as code that can be run and tested again and again.

An order is refunded once. Write it. Then attack it: twice, from two screens, for one cent too much.

No customer ever left over an event bus. They left over the refund.
