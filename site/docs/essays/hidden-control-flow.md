# Hidden control flow

Code that runs without being called is where bugs live.

## You can't read it

A line of code should tell you what happens when it runs. With listeners, hooks, observers, middleware and triggers, it doesn't. Something else runs too, and nothing on the line says so.

You are no longer reading the program. You are reading part of it and guessing the rest.

## The bug is in no line

A message is sent twice. A saved value is changed by something that reacted to the save. A fix in one file breaks another.

Every line is correct. What's wrong is the order things ran in and how many times, and that is written down nowhere.

## Rules don't hold

Every team answers with rules. Keep this pure. Never write from there. Don't call that from a callback.

A rule kept by memory is already broken somewhere. And code is now written faster than anyone reads it, so it is broken sooner.

This is one of the problems that inspired Kissly.
