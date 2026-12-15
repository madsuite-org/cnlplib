# Python: cnlplib

```sh
pip install "cnlplib @ git+https://github.com/madsuite-org/cnlplib#subdirectory=interfaces/cnlplib-py"
pip install "cnlplib[cuda] @ git+https://github.com/madsuite-org/cnlplib#subdirectory=interfaces/cnlplib-py"  # GPU (CuPy)
```

A [cnlp library](https://cnlplib.madsuite.org) (a nonlinear program behind the C ABI of
[`cnlp.h`](../../cnlp.h)) as a numpy-backed model in Python, through ctypes: evaluate it,
solve it with a cnlp solver (Ipopt, MadNLP on the CPU or the GPU) in this process, or
hand it to any solver that takes NLP callbacks (`scipy.optimize`).

```python
import cnlplib

m = cnlplib.CModel("@lv", "lv20_chained_wood", 10000)  # the registry's lv library, model lv20_chained_wood
m = cnlplib.CModel("@emp", "acp", "pglib_opf_case118_ieee")  # a data-set file, by name
m = cnlplib.CModel("/path/to/libmymodel.so", 1000)  # a path: library file or bundle dir
r = cnlplib.solve(m, solver="madnlp")  # r.solution, r.objective
```

`m` exposes `nvar`, `ncon`, `nnzj`, `nnzh`, `x0`, `lvar`, `uvar`, `lcon`, `ucon`,
`minimize`, and the methods `obj(x)`, `grad(x)`, `cons(x)`, `jac_structure()`, `jac(x)`,
`hess_structure()`, `hess(x, y, obj_weight=1.0)`: numpy in, numpy out, structure indices
0-based.

`@name` is looked up on `CNLPLIB_PATH` (or `cnlplib.set_path(*dirs)`), then among the
libraries the `cnlp` command installed in `$CNLPLIB_HOME` (default `~/.cnlplib`); a name
found nowhere is installed there with `cnlp install`
(`curl -fsSL https://cnlplib.madsuite.org/install | sh`), so one copy serves the `cnlp`
command, Julia and Python. `name@nightly` is the nightly build; `cnlplib.update("lv")`
fetches a newer release. `cnlplib.load(path)` bypasses the lookup.

A library may carry several models, each under its own symbol prefix: a leading string
argument selects one (`"lv20_chained_wood"` binds `lv20_chained_wood_new`, `lv20_chained_wood_obj`, ...); without it the prefix
defaults to the library name, and `prefix=` overrides. The remaining arguments
instantiate the model, one per field of its schema, in the library's order, each checked
against the kind and type the schema declares; a table is a dict of equal-length columns:

```python
m = cnlplib.CModel(
    "@mymodel",
    {"i": np.array([1, 2]), "pd": np.array([0.4, 0.3])},  # a table
    np.array([0.9, 0.9]),  # an array
    100.0,  # a scalar
)
```

`available_models(lib)`, `argtype(lib, "lv20_chained_wood")` and `schema(lib, "lv20_chained_wood")` say what a
library carries and what each model takes. `m.variables`, `m.constraints` and
`m.parameters` are the model's named blocks, read-only mappings of name to `BlockRef`, for
`solution(x, m.variables["pg"])`, `multipliers`, `multipliers_lower` and
`multipliers_upper`. A parameter's values are `m["w"]` (or `m[block]`), and `m["w"] = v`
updates them for every later evaluation.

`cnlplib.solve(m, solver="madnlp", **options)` solves with a cnlp solver installed in the
store (`cnlp install madnlp`, `cnlp install ipopt`), in this process: the solver is loaded on
first use and kept, so its start-up is paid once, and it calls the model library's functions
directly, with no Python in between. The solve runs where the model lives: a model created
with `backend="cuda"` is solved on the GPU, through the library's CUDA tier, by a solver
with a GPU entry point (`solver="madnlp"`). It returns the status, objective, iterations,
solution and multipliers (CuPy arrays for a GPU model).

`m.write_solution(path, r)` writes a result as a [cnlp-solution](../../formats/solution.md)
file (through libcnlpio, the library the `cnlp` command installs and Julia uses too), or
with the model's default writer if it names one; `format="cnlp"` or one of `m.writers`
chooses. `m.read_start(path)` reads a solution file back as a start (`x`, `y`, `zl`, `zu`).
A library's own formats are reachable by name: `m.readers` (`name -> kind`),
`CModel(lib, "acopf", input=("matpower", "case.m"))`, `m.read_start(path, reader="matpower")`,
`m.read_parameters("name", path)`.

`m.report_instance()` and `m.report_solution(x, y, zl, zu)` are the library's reports (text
about the instance and about a solution; `""` when it has none). With the library's CUDA
build, `CModel(..., backend="cuda")` evaluates on the GPU: `obj`, `grad`, `cons`, `jac` and
`hess` take and return CuPy arrays.
