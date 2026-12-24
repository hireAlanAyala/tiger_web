# The page

Let's follow one click, from the page to the server and back.

Here's the whole page:

```html
<script type="kissly">
  sig text = "";
</script>

<input oninput="text = event.target.value">
<p>Adding: {{text}}</p>

<button onclick="action.add_todo(genId(), { text })">Add</button>

<ul id="todos"></ul>
```

## 1. Declare a signal

```html
<script type="kissly">
  sig text = "";
</script>
```

`sig` is a special keyword that creates a reactive signal: a value the page watches.

## 2. The page reacts to it

```html
<input oninput="text = event.target.value">
<p>Adding: {{text}}</p>
```

You read and assign a signal like any other variable. When `text` changes, every `{{text}}` on the page changes with it.

That is all client state is in Kissly. Keeping it this simple removes a whole class of footguns: see [Hidden control flow](#hidden-control-flow).

## 3. A click starts an action

```html
<button onclick="action.add_todo(genId(), { text })">Add</button>
```

The browser calls the server as if it were a function in your code. You don't write a fetch or design an API. If `.add_todo` doesn't exist, the build tells you.

## 4. The server answers with HTML

The action runs its phases. The last one, render, writes the answer:

```rust
// [render] .add_todo
pub fn render(ctx: &RenderCtx) -> Answer {
    vec![
        html(format!(
            "<li id='todo-{}'>{}</li>",
            ctx.id,
            esc(&ctx.body.text),
        )),
        signals(sig! { text: "" }),
    ]
}
```

It sends two things back: a new list item, and a new value for `text`.

## 5. The answer lands in the page

```html
<ul id="todos"></ul>
```

The list item appears in the list. The box clears, because `text` is empty again. You wrote no client code for either.

This is why the server draws the page. It shows what was saved, not what the browser guessed would be saved. There is one copy of every rule, so the page and the database can't disagree.

## 6. And it stays current

```rust
// [route] .list_todos
// match GET /todos
// live
```

Add `// live` to a page and every open tab keeps up. When any action changes the todos, the server sends each tab the new HTML.

You subscribe to nothing. Kissly knows what each page read and what each action wrote.
