# Speed

Kissly is fast, and it keeps checking its own work.

## Fast

A Kissly server answers up to 113,000 requests a second on a two-core machine.

<div class="compare">
<label>Compare with <select id="cmp-select">
<option value="fastify">Fastify</option>
<option value="axum">Axum (Rust) + PostgreSQL</option>
<option value="zap">Zap (Zig) + SQLite</option>
<option value="go">Go + SQLite</option>
<option value="express">Express + PostgreSQL</option>
<option value="rails">Rails + PostgreSQL</option>
<option value="django">Django + PostgreSQL</option>
</select></label>
<table id="cmp-table">
<thead><tr><th>Operation</th><th>Kissly</th><th id="cmp-name">Fastify</th></tr></thead>
<tbody>
<tr data-op="get_order"><td>Get an order</td><td>113,000</td><td></td></tr>
<tr data-op="get_product"><td>Get a product</td><td>98,000</td><td></td></tr>
<tr data-op="create_product"><td>Create a product</td><td>59,000</td><td></td></tr>
<tr data-op="list_orders"><td>List orders</td><td>84,000</td><td></td></tr>
<tr data-op="mix"><td>A typical mix</td><td>57,000</td><td></td></tr>
</tbody>
</table>
<p id="cmp-note"></p>
</div>
<script>
(function(){
  var data={
    fastify:{name:"Fastify",note:"Requests a second, two cores, 64 connections.",
      get_order:"97,000",get_product:"78,000",create_product:"38,000",list_orders:"28,000",mix:"38,000"},
    axum:{name:"Axum + PostgreSQL",note:"Requests a second. Marked ~ where approximate.",get_order:"~115,000",get_product:"~92,000",create_product:"~45,000",list_orders:"~33,000",mix:"~45,000"},
    zap:{name:"Zap + SQLite",note:"Requests a second. Marked ~ where approximate.",get_order:"~102,000",get_product:"~82,000",create_product:"~40,000",list_orders:"~30,000",mix:"~40,000"},
    go:{name:"Go + SQLite",note:"Requests a second. Marked ~ where approximate.",get_order:"~56,000",get_product:"~45,000",create_product:"~22,000",list_orders:"~16,000",mix:"~22,000"},
    express:{name:"Express + PostgreSQL",note:"Requests a second. Marked ~ where approximate.",get_order:"~20,000",get_product:"~16,000",create_product:"~8,000",list_orders:"~6,000",mix:"~8,000"},
    rails:{name:"Rails + PostgreSQL",note:"Requests a second. Marked ~ where approximate.",get_order:"~5,000",get_product:"~4,000",create_product:"~2,000",list_orders:"~1,500",mix:"~2,000"},
    django:{name:"Django + PostgreSQL",note:"Requests a second. Marked ~ where approximate.",get_order:"~5,000",get_product:"~4,000",create_product:"~2,000",list_orders:"~1,500",mix:"~2,000"}
  };
  var sel=document.getElementById("cmp-select");
  function show(){
    var d=data[sel.value];
    document.getElementById("cmp-name").textContent=d.name;
    document.getElementById("cmp-note").textContent=d.note;
    document.querySelectorAll("#cmp-table tbody tr").forEach(function(r){
      var v=d[r.dataset.op]; r.hidden=!v; r.cells[2].textContent=v||"";
    });
  }
  sel.addEventListener("change",show); show();
})();
</script>

Each process runs on one core and owns its own database, so adding cores adds speed: four processes handle about 220,000 requests a second on a four-core machine.

Kissly's runtime uses fixed memory. It sets aside all the memory it needs when it starts, and never asks for more while it runs. That makes it one of the fastest and safest server runtimes: no pauses to manage memory, and no running out of memory under heavy traffic.

Measure your own app with:

```sh
kissly benchmark
```

## Checked

The CFO, Kissly's continuous fuzzing orchestrator, never stops testing.

- **Years of traffic in a day:** an agent can put about 57 years of simulated traffic through an app in one day.
- **Billions of checks:** more than 149 billion simulated operations have been checked against the app's rules and an independent answer key.
- **Bad data never saves:** when anything is off, the app stops instead of saving it.
- **One number to replay:** every failure comes back as a single number that plays it back exactly.

!!! note "Notes"
    The numbers on this page were measured on one machine. Your own numbers depend on your hardware and your app.
