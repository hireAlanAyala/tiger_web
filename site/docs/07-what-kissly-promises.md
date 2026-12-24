# Promises

Each promise has an edge, and we'd rather tell you where it is.

- **A failed request can be played back exactly.** Its inputs have to be kept: always in development, and in production with `--failures-inputs`. Playback runs your handlers on what they were given, and never touches the database, runs a worker, sends an email or calls another service.
- **Nothing is half saved.** A change is saved completely or not at all. An email that already went out can't be taken back, which is why a worker only runs after the save.
- **Checks stop the work.** Write down what must always be true, like stock never going below zero, with `assert` in a handler or a `CHECK` in your schema. The moment it isn't, nothing of the request is saved, and Kissly keeps the case for you.
- **Whole families of mistakes never run.** The build refuses them before your code starts: a phase that reads the clock, a render that misses a status, a worker with no time limit. Your own checks catch the rest.
- **One stuck handler can't hang the server.** A handler gets 5 seconds; after that its process is stopped and a new one started. A worker past its own time limit is stopped too.
