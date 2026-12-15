"""
    CNLPLib

A cnlp library (cnlp ABI 0.2, `cnlp.h`) as an `NLPModels.AbstractNLPModel`, for any
NLPModels solver (MadNLP, Ipopt, ...), and the Julia side of the solver interface
(`cnlp_solver.h`).

A model is a `CNLPModel{VT}`: `VT = Vector{Float64}` evaluates through the library's
host callbacks; with `backend = CUDABackend()` (CUDA extension) `VT` is a `CuVector` and the same
instance evaluates through the device tier. A library may carry several models, one
symbol prefix each (`CNLPModel("@grid", :acopf, ...)`), and any number of instances.

```julia
using CNLPLib, MadNLP
m = CNLPModel("@lv", :lv20_chained_wood, 1000)   # installed from the registry on first use
res = madnlp(m)
```

A library carrying its own Julia runtime re-forwards the process's libblastrampoline on
its first call, clearing the host's BLAS. [`load`](@ref) snapshots the host's BLAS
configuration, starts the library's runtime and restores the snapshot before returning;
[`CNLPModel`](@ref) restores it again after its first call (for a library without the
library-level entry point that `load` calls), and [`CNLPLib.restore_blas!`](@ref) does
so at any time.
"""
module CNLPLib

using Libdl
import Mmap
using LinearAlgebra
using PrecompileTools: @setup_workload, @compile_workload
import NLPModels: NLPModels, AbstractNLPModel, NLPModelMeta, Counters,
    increment!, @lencheck

export CNLPModel, argtype, available_models, schema_json, set_path!,
    variables, constraints, parameters, value, value!,
    solution, multipliers, multipliers_L, multipliers_U, writers, write_solution, default_writer,
    report_instance, report_solution,
    readers, default_reader, read_start, read_parameters!

# documented API that is not exported (reached as `CNLPLib.name`)
@static if VERSION >= v"1.11"
    eval(Meta.parse("public CNLPError, CLib, BlockRef, lib, load, install, update!, data_file, " *
                    "ProblemModel, CNLPProblem, CNLPResult, CNLPDeviceProblem, CallbackError, " *
                    "problem, device_problem, set_result!, set_failure!, solver_options, serve, " *
                    "copyout, blas_state, restore_blas!, CompileTrace, ModelProblem, " *
                    "start_multipliers, tracing, report, compile_ns, CNLP_SOLVED, CNLP_ACCEPTABLE, " *
                    "CNLP_INFEASIBLE, CNLP_UNBOUNDED, CNLP_ITERATION_LIMIT, CNLP_TIME_LIMIT, " *
                    "CNLP_ERROR, CNLP_SOLVER_VERSION, CNLP_DEVICE_CUDA, eval_statements"))
end

include("registry.jl")

"""
    CLib

Handle to a loaded NLP shared library: the `dlopen` handle plus the snapshot
of the host's BLAS forwarding taken *before* the library was loaded. Create
with [`load`](@ref).
"""
struct CLib
    path::String
    handle::Ptr{Cvoid}
    blas_libs::Vector{String}
end

# ── library path registry ────────────────────────────────────────────────────

const _PATHS = String[]
const _LIBS = Dict{String, CLib}()

"""
    set_path!(dirs...)

Set the library search path used by name-based loading (`CNLPLib.lib("acopf")`,
`CNLPModel("@acopf", ...)`). Initialized from the colon-separated
`CNLPLIB_PATH` environment variable; calling `set_path!` replaces it.
"""
function set_path!(dirs::AbstractString...)
    empty!(_PATHS)
    append!(_PATHS, String.(dirs))
    empty!(_LIBS)   # a name may resolve elsewhere now
    return copy(_PATHS)
end

# where a bundle keeps its shared libraries: lib/, and bin/ on Windows (juliac's layout there,
# where a DLL's dependencies are found next to it)
const _LIBDIR = Sys.iswindows() ? "bin" : "lib"

function _paths()
    if isempty(_PATHS)
        env = get(ENV, "CNLPLIB_PATH", "")
        isempty(env) || append!(_PATHS, split(env, Sys.iswindows() ? ";" : ":"))
    end
    return _PATHS
end

"""
    lib(name::AbstractString) -> CLib

The library `name`, loaded and cached by name: `lib<name>.<dlext>` on the search path
([`set_path!`](@ref) / `CNLPLIB_PATH`; also under `<dir>/<name>/lib/` and `<dir>/lib/`),
else among the libraries the `cnlp` command installed (`\$CNLPLIB_HOME/lib`), else
installed there now from the registry ([`install`](@ref)). `name@nightly` takes the
registry's nightly build.
"""
function lib(name::AbstractString)
    get!(_LIBS, String(name)) do
        base = first(split(name, '@'))   # `emp@nightly`: the registry's channel
        fname = "lib" * base * "." * Libdl.dlext
        if base == name
            for d in _paths(), cand in (joinpath(d, fname), joinpath(d, name, _LIBDIR, fname), joinpath(d, _LIBDIR, fname))
                isfile(cand) && return load(cand)
            end
        end
        return load(_registry_lib(name))
    end
end

"""
    load(path::AbstractString) -> CLib

Snapshot the host's BLAS configuration, then `dlopen` the library with
`RTLD_LOCAL | RTLD_DEEPBIND`.

A juliac library must be a bundle (`juliac --bundle`, as the registry ships them), which
carries a Julia runtime of its own; an unbundled one, linked against the standard
`libjulia`, would share this session's runtime and abort the process, so it is refused.
"""
# Whether a library asks for the standard libjulia by name (a bundle's libjulia has a salted
# name, `<salt>_libjulia.so.1.13`; a plain C library asks for none): its DT_NEEDED entries,
# read from the ELF64 dynamic section. Not ELF64 little-endian (macOS, a script): false.
function _unbundled(path::AbstractString)
    isfile(path) || return false
    b = Mmap.mmap(path)
    (length(b) >= 64 && b[1:4] == [0x7f, UInt8('E'), UInt8('L'), UInt8('F')] && b[5] == 2 && b[6] == 1) || return false
    u64(o) = ltoh(reinterpret(UInt64, view(b, o+1:o+8))[1])
    u16(o) = ltoh(reinterpret(UInt16, view(b, o+1:o+2))[1])
    phoff, phnum = u64(0x20), Int(u16(0x38))
    loads, dyn = Tuple{UInt64, UInt64, UInt64}[], nothing     # (vaddr, offset, size)
    for k in 0:(phnum - 1)
        h = Int(phoff) + 56k
        h + 56 <= length(b) || return false
        t = ltoh(reinterpret(UInt32, view(b, h+1:h+4))[1])
        t == 1 && push!(loads, (u64(h + 16), u64(h + 8), u64(h + 32)))
        t == 2 && (dyn = (u64(h + 8), u64(h + 32)))
    end
    dyn === nothing && return false
    off(v) = (for (va, o, n) in loads; va <= v < va + n && return Int(o + v - va); end; nothing)
    strtab, needed = nothing, UInt64[]
    for o in Int(dyn[1]):16:(Int(dyn[1] + dyn[2]) - 16)
        tag = u64(o)
        tag == 0 && break
        tag == 5 && (strtab = u64(o + 8))
        tag == 1 && push!(needed, u64(o + 8))
    end
    st = strtab === nothing ? nothing : off(strtab)
    st === nothing && return false
    for n in needed
        s = st + Int(n)
        e = findnext(==(0x00), b, s + 1)
        e === nothing && continue
        occursin(r"^libjulia\.so\.\d", String(b[s+1:e-1])) && return true
    end
    return false
end

function load(path::AbstractString)
    _unbundled(path) && throw(ArgumentError(
        "$path is an unbundled juliac library (it links the standard libjulia): build it as a " *
        "bundle (`juliac --bundle`), which carries its own Julia runtime"))
    blas_libs = blas_state()
    # absolute: Windows looks for a DLL's dependencies next to it only when it is opened
    # by an absolute path (and dlopen reads a slash-free relative path as a soname)
    path = abspath(path)
    handle = Libdl.dlopen(path, Libdl.RTLD_LOCAL | Libdl.RTLD_DEEPBIND)
    lib = CLib(path, handle, blas_libs)
    # Start the library's runtime here, so that its re-forwarding of the shared
    # libblastrampoline happens inside `load` and is undone before `load` returns.
    # Left to the caller's first call, it is undone only if that call is a
    # `CNLPModel`: a library driven by plain `ccall`s left the host without its
    # BLAS, and the next `load` then took that state as the host's.
    _start_runtime(lib)
    return restore_blas!(lib)
end

# Every library-level entry point of a compiled library starts its runtime;
# `cnlp_nmodels` is the one that takes no arguments. A library without it starts
# on its first model call, which `CNLPModel` follows with `restore_blas!`.
function _start_runtime(lib::CLib)
    n = Libdl.dlsym(lib.handle, :cnlp_nmodels; throw_error = false)
    n === nothing || ccall(n, Int64, ())
    return nothing
end

"""
    restore_blas!(lib::CLib)

Re-forward the host's libblastrampoline to the BLAS/LAPACK libraries that were
active before `lib` was loaded. Idempotent; called automatically by
[`CNLPModel`](@ref) after the library's first call.
"""
restore_blas!(lib::CLib) = (restore_blas!(lib.blas_libs); lib)

"""
    CNLPModel{VT}

A model instance of a cnlp library as an `AbstractNLPModel{Float64, VT}`. `VT` is where
the solver's vectors live: `Vector{Float64}` on the host, a GPU vector type for a model
built with `backend = CUDABackend()` (the evaluation pointers are then the library's device tier).
Structure, layout, parameters, readers and writers are instance state and work the same
for every `VT`.
"""
struct CNLPModel{VT <: AbstractVector{Float64}, IT <: AbstractVector{Int}} <: AbstractNLPModel{Float64, VT}
    meta::NLPModelMeta{Float64, VT}
    counters::Counters
    lib::CLib
    id::Int64
    # evaluation: the host callbacks, or the device tier (`P_*_d`)
    obj_p::Ptr{Cvoid}
    grad_p::Ptr{Cvoid}
    cons_p::Ptr{Cvoid}
    jac_p::Ptr{Cvoid}
    hess_p::Ptr{Cvoid}
    # the sparsity structures, read once on the host
    jrows::Vector{Int}
    jcols::Vector{Int}
    hrows::Vector{Int}
    hcols::Vector{Int}
    # the same structures where VT lives, value buffers for the products, and the
    # zero multipliers of the objective-only Hessian
    vjrows::IT
    vjcols::IT
    vhrows::IT
    vhcols::IT
    jbuf::VT
    hbuf::VT
    zeroy::VT
    # the model's named blocks and the prefix they are addressed under
    prefix::String
    vars::NamedTuple
    cons::NamedTuple
    pars::NamedTuple
end

"""
    BlockRef

A named block of a model (a variable, constraint or parameter): `offset` (0-based) and
`length` of its slice, `dims` its shape, `index` the library's own numbering, used by
[`value`](@ref) / [`value!`](@ref).
"""
struct BlockRef
    name::Symbol
    kind::Symbol          # :var, :con, :par
    offset::Int
    length::Int
    dims::Dims
    index::Int64
end

Base.length(b::BlockRef) = b.length
Base.size(b::BlockRef) = b.dims

Base.show(io::IO, b::BlockRef) = print(
    io, "BlockRef(:", b.name, ", ", b.kind, ", ", join(b.dims, "×"),
    " at ", b.offset, ")")

# The ABI's string convention: call once with a null buffer to size, once to fill. `args`
# are the leading Int64 arguments (none, an index, or an id and an index).
function _copyout(fp::Ptr{Cvoid}, args::Vararg{Int64, N}) where {N}
    f(buf, cap) = N == 0 ? ccall(fp, Int64, (Ptr{UInt8}, Int64), buf, cap) :
                  N == 1 ? ccall(fp, Int64, (Int64, Ptr{UInt8}, Int64), args[1], buf, cap) :
                  ccall(fp, Int64, (Int64, Int64, Ptr{UInt8}, Int64), args[1], args[2], buf, cap)
    n = f(C_NULL, Int64(0))
    n <= 0 && return ""
    buf = Vector{UInt8}(undef, n)
    f(buf, n)
    return String(buf)
end

# The library's published layout, or empty tuples when it publishes none: named blocks are
# an optional tier, and a failing layout query must not make the model unusable.
function _read_layout(lib::CLib, prefix::AbstractString, id::Int64)
    nb = Libdl.dlsym(lib.handle, Symbol(prefix, "_nblocks"); throw_error = false)
    nb === nothing && return ((;), (;), (;))
    try
        return _read_layout_strict(lib, prefix, id, nb)
    catch err
        @warn "reading the named-block layout of `$prefix` failed; the model
               works, but variables/constraints/parameters will report no blocks" err
        return ((;), (;), (;))
    end
end

function _read_layout_strict(lib::CLib, prefix::AbstractString, id::Int64, nb::Ptr{Cvoid})
    n = ccall(nb, Int64, (Int64,), id)
    n < 0 && return ((;), (;), (;))
    bp = Libdl.dlsym(lib.handle, Symbol(prefix, "_block"))
    np = Libdl.dlsym(lib.handle, Symbol(prefix, "_block_name"))
    vars, cons, pars = Pair{Symbol,BlockRef}[], Pair{Symbol,BlockRef}[], Pair{Symbol,BlockRef}[]
    for k in 0:(Int(n) - 1)
        out = zeros(Int64, 4 + 8)
        _check(ccall(bp, Int64, (Int64, Int64, Ptr{Int64}), id, Int64(k), out),
               Symbol(prefix, "_block"))
        name = Symbol(_copyout(np, id, Int64(k)))
        nd = Int(out[4])
        b = BlockRef(name,
                     out[1] == 0 ? :var : out[1] == 1 ? :con : :par,
                     Int(out[2]), Int(out[3]),
                     Dims(Int(out[4 + i]) for i in 1:nd),
                     Int64(k))
        push!(b.kind === :var ? vars : b.kind === :con ? cons : pars, name => b)
    end
    return (NamedTuple(vars), NamedTuple(cons), NamedTuple(pars))
end

"""
    CNLPError(msg)

A cnlp library refused an operation: one of its functions returned a failure status, or it
reported its data inconsistent. Arguments the library cannot take are an `ArgumentError`.
"""
struct CNLPError <: Exception
    msg::String
end
Base.showerror(io::IO, e::CNLPError) = print(io, "CNLPError: ", e.msg)

@noinline _status_error(sym, st) = throw(CNLPError("$sym returned nonzero status $st"))

@inline function _check(st::Int64, sym::Symbol)
    st == 0 || _status_error(sym, st)
    return nothing
end

"""
    schema_json(lib::CLib; prefix = "rec") -> Union{String, Nothing}
    schema_json(lib::CLib, model::Symbol)

The model's data schema (`<prefix>_schema`, builder-tier libraries): JSON describing the
fields, their kinds (scalar/array/table) and types. `nothing` for a model without one.
"""
function schema_json(lib::CLib; prefix::AbstractString = "rec")
    fp = Libdl.dlsym(lib.handle, Symbol(prefix, "_schema"); throw_error = false)
    return fp === nothing ? nothing : _copyout(fp)
end

schema_json(lib::CLib, model::Symbol) = schema_json(lib; prefix = String(model))

# Top-level field names from the schema JSON, in declaration order: field objects sit at
# bracket depth 2 inside "fields" (table columns, at depth 4, are excluded).
function _schema_field_names(json::AbstractString)
    names = String[]
    r = findfirst("\"fields\"", json)
    r === nothing && throw(CNLPError("library schema has no \"fields\" array"))
    depth = 0
    i = last(r)
    while i < lastindex(json)
        i = nextind(json, i)
        ch = json[i]
        if ch == '[' || ch == '{'
            depth += 1
        elseif ch == ']' || ch == '}'
            depth -= 1
            depth <= 0 && break
        elseif ch == '"'
            j = findnext('"', json, nextind(json, i))
            tok = json[nextind(json, i):prevind(json, j)]
            if depth == 2 && tok == "name"
                k1 = findnext('"', json, nextind(json, j))
                k2 = findnext('"', json, nextind(json, k1))
                push!(names, json[nextind(json, k1):prevind(json, k2)])
                i = k2
            else
                i = j
            end
        end
    end
    return names
end

# ── Instantiation: positional arguments → model id ───────────────────────────
# One value per schema field, in the library's order: a scalar, an array, or a table (a
# vector of named tuples, sent column by column). A lone string goes to `<prefix>_new_str`,
# a lone integer to `<prefix>_new` when the library exports it, no arguments to
# `<prefix>_new(0)` when `<prefix>_nargs()` is 0; everything else goes through the builder.

function _instantiate(lib::CLib, prefix::AbstractString, args::Tuple)
    if length(args) == 1 && args[1] isa AbstractString
        p = Libdl.dlsym(lib.handle, Symbol(prefix, "_new_str"); throw_error = false)
        p === nothing && throw(ArgumentError(
            "`$prefix` has no string entry point (`$(prefix)_new_str`); its " *
            "signature is `" * _argtype(lib, prefix) * "`"))
        # a data-set file by name, as `cnlp solve` takes one; any other string as given
        id = ccall(p, Int64, (Cstring,), _string_arg(args[1]))
        id > 0 || _status_error(Symbol(prefix, "_new_str"), id)
        return id
    end
    if length(args) == 1 && args[1] isa Integer
        p = Libdl.dlsym(lib.handle, Symbol(prefix, "_new"); throw_error = false)
        if p !== nothing
            id = ccall(p, Int64, (Int64,), Int64(args[1]))
            id > 0 || _status_error(Symbol(prefix, "_new"), id)
            return id
        end
    end
    if isempty(args)
        q = Libdl.dlsym(lib.handle, Symbol(prefix, "_nargs"); throw_error = false)
        if q !== nothing && ccall(q, Int64, ()) == 0
            p = Libdl.dlsym(lib.handle, Symbol(prefix, "_new"))
            id = ccall(p, Int64, (Int64,), Int64(0))
            id > 0 || _status_error(Symbol(prefix, "_new"), id)
            return id
        end
    end
    return _fill_data(lib, prefix, _bind(lib, prefix, args))
end

# Positional arguments against the schema's field order, checked for arity here rather than
# by the library several calls later.
function _bind(lib::CLib, prefix::AbstractString, args::Tuple)
    # a prefix that exports nothing names no model; one with a model but no builder
    # instantiates from a single integer
    Libdl.dlsym(lib.handle, Symbol(prefix, "_data_begin"); throw_error = false) === nothing &&
        (_require_model(lib, Symbol(prefix)); true) &&
        throw(ArgumentError("this library has no builder surface: it instantiates from a " *
                            "single integer, `CNLPModel(lib, n)`"))
    names = _schema_field_names(schema_json(lib; prefix = prefix))
    length(names) == length(args) || throw(ArgumentError(
        "given $(length(args)) argument$(length(args) == 1 ? "" : "s") but the " *
        "library's schema declares $(length(names)) field" *
        "$(length(names) == 1 ? "" : "s")" *
        (isempty(names) ? "" : ": " * join(names, ", "))))
    return NamedTuple{Tuple(Symbol.(names))}(args)
end

# One builder field, by value dispatch: numbers are scalars, numeric vectors
# are arrays, vectors of named tuples are tables (sent column-by-column). The
# library itself validates names, kinds, completeness and column lengths.
_push_field(fp, sym, b, f, val::AbstractFloat) =
    _check(ccall(fp(:set_scalar_f64), Int64, (Int64, Cstring, Cdouble),
        b, f, Cdouble(val)), sym(:set_scalar_f64))
_push_field(fp, sym, b, f, val::Integer) =
    _check(ccall(fp(:set_scalar_i64), Int64, (Int64, Cstring, Clonglong),
        b, f, Clonglong(val)), sym(:set_scalar_i64))
_push_field(fp, sym, b, f, val::AbstractVector{<:AbstractFloat}) =
    _check(ccall(fp(:set_array_f64), Int64, (Int64, Cstring, Ptr{Cdouble}, Int64),
        b, f, convert(Vector{Float64}, val), Int64(length(val))), sym(:set_array_f64))
_push_field(fp, sym, b, f, val::AbstractVector{<:Integer}) =
    _check(ccall(fp(:set_array_i64), Int64, (Int64, Cstring, Ptr{Clonglong}, Int64),
        b, f, convert(Vector{Int64}, val), Int64(length(val))), sym(:set_array_i64))
function _push_field(fp, sym, b, f, val::AbstractVector{<:NamedTuple})
    for cn in fieldnames(eltype(val))
        _push_col(fp, sym, b, f, string(cn), [getfield(r, cn) for r in val])
    end
end
_push_field(fp, sym, b, f, val) =
    throw(ArgumentError("unsupported field $f::$(typeof(val)): fields must be numbers, " *
                        "numeric vectors, or vectors of named tuples of numbers"))

_push_col(fp, sym, b, f, c, col::AbstractVector{<:AbstractFloat}) =
    _check(ccall(fp(:set_col_f64), Int64, (Int64, Cstring, Cstring, Ptr{Cdouble}, Int64),
        b, f, c, convert(Vector{Float64}, col), Int64(length(col))), sym(:set_col_f64))
_push_col(fp, sym, b, f, c, col::AbstractVector{<:Integer}) =
    _check(ccall(fp(:set_col_i64), Int64, (Int64, Cstring, Cstring, Ptr{Clonglong}, Int64),
        b, f, c, convert(Vector{Int64}, col), Int64(length(col))), sym(:set_col_i64))
_push_col(fp, sym, b, f, c, col) =
    throw(ArgumentError("unsupported column type $(eltype(col)) for $f.$c"))

function _fill_data(lib::CLib, prefix::AbstractString, data::NamedTuple)
    sym(s) = Symbol(prefix, "_", s)
    fp(s) = Libdl.dlsym(lib.handle, sym(s))
    b = ccall(fp(:data_begin), Int64, ())
    b > 0 || _status_error(sym(:data_begin), b)
    for (fname, val) in pairs(data)
        _push_field(fp, sym, b, string(fname), val)
    end
    ccall(fp(:data_ready), Int64, (Int64,), b) == 1 ||
        throw(CNLPError("library reports data incomplete or inconsistent after all fields were set"))
    id = ccall(fp(:new_from_data), Int64, (Int64,), b)
    id > 0 || _status_error(sym(:new_from_data), id)
    return id
end

"""
    CNLPModel(lib::CLib, arg1, arg2, ...; prefix = "rec", name = basename(lib.path),
              backend = nothing, input = nothing)

A model instance of `lib`, as an `AbstractNLPModel`. The arguments instantiate it: one
value per field of the model's schema, in the library's order, each a number, a numeric
vector, or a table (a vector of named tuples). A lone integer or string goes to the
model's own entry point when it has one; no arguments instantiate a model that takes none.
`input = :reader => path` instantiates through one of the model's instance readers
instead ([`readers`](@ref)). `backend = CUDABackend()` evaluates on the GPU through the
library's device tier (CUDA extension: `using CUDA` or `using CUDACore`).

    m = CNLPModel(lib, 1000; prefix = "rosen")             # rosen_new(1000)
    m = CNLPModel(lib, [(i = 1, pd = 0.4)], [0.9], 100.0)  # table, array, scalar
"""
function CNLPModel(
    lib::CLib,
    args...;
    prefix::AbstractString = "rec",
    name::AbstractString = basename(lib.path),
    backend = nothing,
    input::Union{Nothing, Pair} = nothing,
)
    sym(s) = Symbol(prefix, "_", s)
    fp(s) = Libdl.dlsym(lib.handle, sym(s))

    id = if input === nothing
        _instantiate(lib, prefix, args)
    else
        isempty(args) || throw(ArgumentError("give either instantiation arguments or `input`, not both"))
        _instantiate_reader(lib, prefix, Symbol(first(input)), String(last(input)))
    end
    # the library's lazy runtime initialization has happened by now
    restore_blas!(lib)

    nvar = Int(ccall(fp(:nvar), Int64, (Int64,), id))
    ncon = Int(ccall(fp(:ncon), Int64, (Int64,), id))
    nnzj = Int(ccall(fp(:nnzj), Int64, (Int64,), id))
    nnzh = Int(ccall(fp(:nnzh), Int64, (Int64,), id))

    x0 = zeros(nvar); lvar = zeros(nvar); uvar = zeros(nvar)
    lcon = zeros(ncon); ucon = zeros(ncon)
    st = ccall(fp(:meta), Int64,
        (Int64, Ptr{Cdouble}, Ptr{Cdouble}, Ptr{Cdouble}, Ptr{Cdouble}, Ptr{Cdouble}),
        id, x0, lvar, uvar, lcon, ucon)
    _check(st, sym(:meta))

    # The objective sense is optional in the ABI: a library without P_minimize
    # minimizes.
    mp = Libdl.dlsym(lib.handle, sym(:minimize); throw_error = false)
    minimize = mp === nothing ? true : ccall(mp, Int64, (Int64,), id) != 0

    meta = NLPModelMeta(
        nvar; ncon = ncon, nnzj = nnzj, nnzh = nnzh,
        x0 = x0, lvar = lvar, uvar = uvar, lcon = lcon, ucon = ucon,
        minimize = minimize, name = String(name),
    )
    vars, cons, pars = _read_layout(lib, prefix, id)
    jrows, jcols = _structure(fp(:jac_structure), id, nnzj, sym(:jac_structure))
    hrows, hcols = _structure(fp(:hess_structure), id, nnzh, sym(:hess_structure))
    m = CNLPModel(
        meta, Counters(), lib, id,
        fp(:obj), fp(:grad), fp(:cons), fp(:jac), fp(:hess),
        jrows, jcols, hrows, hcols, jrows, jcols, hrows, hcols,
        Vector{Float64}(undef, nnzj), Vector{Float64}(undef, nnzh), zeros(ncon),
        String(prefix), vars, cons, pars,
    )
    # once more: in a multi-model library, the structure calls above are the first entries
    # into this model's code and can clobber the trampoline again
    restore_blas!(lib)
    backend === nothing && return m
    hasmethod(_device_model, Tuple{typeof(backend), typeof(m)}) || throw(ArgumentError(
        "no GPU support for `backend = $backend`: for CUDABackend(), load `CUDA` or `CUDACore`"))
    return _device_model(backend, m)
end

"""
    _device_model(backend, m::CNLPModel)

The same instance as `m` with `VT` on `backend`, evaluated through the device tier.
Methods live in package extensions.
"""
function _device_model end

# A sparsity structure (1-based COO), read from the library.
function _structure(fp::Ptr{Cvoid}, id::Int64, nnz::Int, name::Symbol)
    r = Vector{Int}(undef, nnz); c = Vector{Int}(undef, nnz)
    _check(ccall(fp, Int64, (Int64, Ptr{Int64}, Ptr{Int64}), id, r, c), name)
    return r, c
end

"""
    CNLPModel(spec::AbstractString, arg1, arg2, ...; kwargs...)

`"@name"` is a library name, resolved by [`lib`](@ref); any other string is a path to the
shared library or to a bundle directory containing `lib/lib<name>.<ext>`. The prefix
defaults to the name (`.../librosen.so` and `/path/to/rosen/` give `"rosen"`).

    m = CNLPModel("@acopf", bus, vmin, 100.0)     # search path or registry
    m = CNLPModel("/opt/models/rosen", 1000)      # a path
"""
function CNLPModel(
    spec::AbstractString, args...;
    prefix::AbstractString = _default_prefix(spec), kwargs...,
)
    return CNLPModel(_resolve_spec(spec), args...; prefix = prefix, kwargs...)
end

"""
    CNLPModel(lib, model::Symbol, arg1, arg2, ...; name = String(model))

A model of a library carrying several, by name: the symbol is the prefix its functions are
exported under (`:acopf` binds `acopf_new`, `acopf_obj`, ...). `lib` is a `CLib`, an
`"@name"`, or a path.

    m = CNLPModel("@grid", :acopf, bus, 100.0)   # acopf_* inside libgrid.so
    d = CNLPModel("@grid", :dcopf, bus)          # dcopf_* in the same library
"""
function CNLPModel(
    lib::CLib, model::Symbol, args...; name::AbstractString = String(model), kwargs...,
)
    # naming the model and passing `prefix=` are the same knob: not both
    haskey(kwargs, :prefix) &&
        throw(ArgumentError("name the model either as `$(repr(model))` or with `prefix =`, not both"))
    _require_model(lib, model)
    return CNLPModel(lib, args...; prefix = String(model), name = name, kwargs...)
end

# `_nvar` is the witness: the ABI requires it of every model however it is instantiated.
function _require_model(lib::CLib, model::Symbol)
    Libdl.dlsym(lib.handle, Symbol(model, "_nvar"); throw_error = false) === nothing &&
        throw(ArgumentError("library $(lib.path) carries no model named `$model` " *
                            "(it exports no `$(model)_nvar`)"))
    return nothing
end

function CNLPModel(spec::AbstractString, model::Symbol, args...; kwargs...)
    return CNLPModel(_resolve_spec(spec), model, args...; kwargs...)
end

# `@name` is a library name; any other string is a filesystem path, as written.
_is_name(spec::AbstractString) = startswith(spec, "@")

_default_prefix(spec::AbstractString) =
    _is_name(spec) ? String(first(split(spec[2:end], '@'))) : _prefix_from_path(spec)

# `librosen.so` → `rosen`; a bundle directory or another file name keeps its stem.
function _prefix_from_path(path::AbstractString)
    base = first(splitext(basename(rstrip(path, '/'))))
    return startswith(base, "lib") && length(base) > 3 ? base[4:end] : base
end

# A shared library, or a bundle directory with the library inside. Absolute, since `dlopen`
# treats a slash-free relative path like `qp.so` as a soname to search for.
function _resolve_path(spec::AbstractString)
    isfile(spec) && return abspath(spec)
    if isdir(spec)
        fname = "lib" * basename(rstrip(spec, '/')) * "." * Libdl.dlext
        for cand in (joinpath(spec, _LIBDIR, fname), joinpath(spec, fname))
            isfile(cand) && return abspath(cand)
        end
        throw(ArgumentError("no shared library in $spec (tried $_LIBDIR/$fname and $fname)"))
    end
    throw(ArgumentError("no shared library at $spec"))
end

# Cached with the name-resolved libraries: absolute paths cannot collide with names.
_resolve_spec(spec::AbstractString) =
    _is_name(spec) ? lib(spec[2:end]) :
    get!(() -> load(_resolve_path(spec)), _LIBS, abspath(spec))

"""
    argtype(lib, model) -> String

What the model instantiates from: the types its entry point takes, in order, each
optionally followed by `|` and a description; `""` for a model that takes nothing or a
library that publishes no signature.

    argtype(lib, :acopf)   # "int|arg1,Vector{f64}|v0,Table{i::int pd::f64}|bus"
"""
argtype(lib::CLib, model::Union{Symbol, AbstractString}) = _argtype(lib, String(model))
argtype(spec::AbstractString, model::Union{Symbol, AbstractString}) =
    _argtype(_resolve_spec(spec), String(model))

function _argtype(lib::CLib, prefix::AbstractString)
    fp = Libdl.dlsym(lib.handle, Symbol(prefix, "_argtype"); throw_error = false)
    return fp === nothing ? "" : _copyout(fp)
end

"""
    available_models(lib) -> Vector{Symbol}

The models the library carries, by name (`cnlp_nmodels`, `cnlp_model_name`); empty for a
library that publishes no catalogue.
"""
available_models(lib::CLib) = _catalogue(lib)
available_models(spec::AbstractString) = _catalogue(_resolve_spec(spec))

function _catalogue(lib::CLib)
    n = Libdl.dlsym(lib.handle, :cnlp_nmodels; throw_error = false)
    n === nothing && return Symbol[]
    count = ccall(n, Int64, ())
    count <= 0 && return Symbol[]
    np = Libdl.dlsym(lib.handle, :cnlp_model_name)
    return [Symbol(_copyout(np, Int64(k))) for k in 0:(Int(count) - 1)]
end

# ── Named blocks ─────────────────────────────────────────────────────────────

"""
    variables(model[, name])
    constraints(model[, name])
    parameters(model[, name])

The model's named blocks of that kind, as a `NamedTuple` of [`BlockRef`](@ref)s, or one of
them by name; empty for a library that publishes none. Use them with [`solution`](@ref),
[`multipliers`](@ref), [`multipliers_L`](@ref) / [`multipliers_U`](@ref), and
[`value`](@ref) / [`value!`](@ref) for parameters.

    m = CNLPModel("@grid", :acopf, bus)
    keys(variables(m))                 # (:pg, :qg, :vm, :va)
    solution(result, variables(m, :pg))
"""
variables(m::CNLPModel) = getfield(m, :vars)

@doc (@doc variables)
constraints(m::CNLPModel) = getfield(m, :cons)

@doc (@doc variables)
parameters(m::CNLPModel) = getfield(m, :pars)

variables(m::CNLPModel, name::Symbol) = _named_block(m, :var, name)
@doc (@doc variables)
constraints(m::CNLPModel, name::Symbol) = _named_block(m, :con, name)
@doc (@doc variables)
parameters(m::CNLPModel, name::Symbol) = _named_block(m, :par, name)

# A name of another kind names the accessor that would work; a typo lists what exists.
function _named_block(m::CNLPModel, kind::Symbol, name::Symbol)
    nt = kind === :var ? variables(m) : kind === :con ? constraints(m) : parameters(m)
    haskey(nt, name) && return nt[name]
    for (k, other) in ((:var, variables(m)), (:con, constraints(m)), (:par, parameters(m)))
        if haskey(other, name)
            fn = k === :var ? "variables" : k === :con ? "constraints" : "parameters"
            throw(ArgumentError("`$name` is a $(k === :var ? "variable" :
                k === :con ? "constraint" : "parameter") ($fn), not a $kind"))
        end
    end
    what = kind === :var ? "variable" : kind === :con ? "constraint" : "parameter"
    throw(ArgumentError(
        "this model has no named $what `$name`; it has $(keys(nt))" *
        (isempty(keys(nt)) ?
         " (none — this library publishes no named blocks)" : "")))
end

# The block's slice of a vector, in the block's shape.
_block(v::AbstractVector, b::BlockRef) =
    reshape(view(v, (b.offset + 1):(b.offset + b.length)), b.dims...)

"""
    solution(result, block)
    multipliers(result, block)
    multipliers_L(result, block)
    multipliers_U(result, block)

The part of `result.solution` belonging to variable `block`, the dual variables for
constraint `block`, and the lower- and upper-bound duals for variable `block`, each
reshaped to the block's dimensions. `result` is a solver result, or the bare vector.
"""
solution(result, b::BlockRef) = _block(result.solution, b)
solution(x::AbstractVector, b::BlockRef) = _block(x, b)

@doc (@doc solution)
multipliers(result, b::BlockRef) = _block(result.multipliers, b)
multipliers(y::AbstractVector, b::BlockRef) = _block(y, b)

@doc (@doc solution)
multipliers_L(result, b::BlockRef) = _block(result.multipliers_L, b)
multipliers_L(z::AbstractVector, b::BlockRef) = _block(z, b)

@doc (@doc solution)
multipliers_U(result, b::BlockRef) = _block(result.multipliers_U, b)
multipliers_U(z::AbstractVector, b::BlockRef) = _block(z, b)

"""
    value(model, param)
    value!(model, param, values)

Read (a copy of) or update a parameter block's values, per instance: a write takes effect
for every later evaluation of this instance.
"""
function value(m::CNLPModel, b::BlockRef)
    b.kind === :par || throw(ArgumentError("`$(b.name)` is a $(b.kind), not a parameter"))
    out = Vector{Float64}(undef, b.length)
    fp = Libdl.dlsym(m.lib.handle, Symbol(m.prefix, "_get_value"))
    _check(ccall(fp, Int64, (Int64, Int64, Ptr{Cdouble}, Int64),
                 m.id, b.index, out, Int64(b.length)), Symbol(m.prefix, "_get_value"))
    return reshape(out, b.dims...)
end

@doc (@doc value)
function value!(m::CNLPModel, b::BlockRef, values)
    b.kind === :par || throw(ArgumentError("`$(b.name)` is a $(b.kind), not a parameter"))
    v = convert(Vector{Float64}, vec(collect(values)))
    length(v) == b.length || throw(DimensionMismatch(
        "parameter `$(b.name)` has $(b.length) elements, got $(length(v))"))
    fp = Libdl.dlsym(m.lib.handle, Symbol(m.prefix, "_set_value"))
    _check(ccall(fp, Int64, (Int64, Int64, Ptr{Cdouble}, Int64),
                 m.id, b.index, v, Int64(b.length)), Symbol(m.prefix, "_set_value"))
    return m
end

# ── evaluation, for every VT ──────────────────────────────────────────────────────
# Two hooks are specialized per storage by the extensions: `_ptr`, an array as the raw
# pointer the ABI takes (a host array converts itself in `ccall`), and `_sync`, which
# orders the library's reads after our writes (a no-op on the host). The products
# assemble from the COO values the ABI provides through `_coo_mul!` and `_sym_mul!`.

_ptr(a::AbstractVector{Float64}) = a
_sync(::CNLPModel) = nothing

function NLPModels.obj(m::CNLPModel, x::AbstractVector{Float64})
    @lencheck m.meta.nvar x
    increment!(m, :neval_obj)
    _sync(m)
    out = Ref{Cdouble}(0.0)
    _check(ccall(m.obj_p, Int64, (Int64, Ptr{Cdouble}, Ptr{Cdouble}), m.id, _ptr(x), out), :obj)
    return out[]
end

function NLPModels.grad!(m::CNLPModel, x::AbstractVector{Float64}, g::AbstractVector{Float64})
    @lencheck m.meta.nvar x g
    increment!(m, :neval_grad)
    _sync(m)
    _check(ccall(m.grad_p, Int64, (Int64, Ptr{Cdouble}, Ptr{Cdouble}), m.id, _ptr(x), _ptr(g)), :grad)
    return g
end

# The ABI draws no linear/nonlinear distinction: all constraints are nonlinear.
for (fn, inc) in ((:cons!, :neval_cons), (:cons_nln!, :neval_cons_nln))
    @eval function NLPModels.$fn(m::CNLPModel, x::AbstractVector{Float64}, c::AbstractVector{Float64})
        @lencheck m.meta.nvar x
        @lencheck m.meta.ncon c
        increment!(m, $(QuoteNode(inc)))
        m.meta.ncon == 0 && return c
        _sync(m)
        _check(ccall(m.cons_p, Int64, (Int64, Ptr{Cdouble}, Ptr{Cdouble}), m.id, _ptr(x), _ptr(c)), :cons)
        return c
    end
end

function NLPModels.jac_structure!(m::CNLPModel, rows::AbstractVector{<:Integer}, cols::AbstractVector{<:Integer})
    @lencheck m.meta.nnzj rows cols
    copyto!(rows, m.jrows); copyto!(cols, m.jcols)
    return rows, cols
end

function NLPModels.hess_structure!(m::CNLPModel, rows::AbstractVector{<:Integer}, cols::AbstractVector{<:Integer})
    @lencheck m.meta.nnzh rows cols
    copyto!(rows, m.hrows); copyto!(cols, m.hcols)
    return rows, cols
end

# all constraints are nonlinear: the `_nln` Jacobian is the Jacobian
NLPModels.jac_nln_structure!(m::CNLPModel, rows::AbstractVector{<:Integer}, cols::AbstractVector{<:Integer}) =
    NLPModels.jac_structure!(m, rows, cols)
function NLPModels.jac_nln_coord!(m::CNLPModel, x::AbstractVector{Float64}, vals::AbstractVector{Float64})
    increment!(m, :neval_jac_nln)
    return _jac!(m, x, vals)
end

function NLPModels.jac_coord!(m::CNLPModel, x::AbstractVector{Float64}, vals::AbstractVector{Float64})
    increment!(m, :neval_jac)
    return _jac!(m, x, vals)
end

function _jac!(m::CNLPModel, x::AbstractVector{Float64}, vals::AbstractVector{Float64})
    @lencheck m.meta.nvar x
    @lencheck m.meta.nnzj vals
    m.meta.nnzj == 0 && return vals
    _sync(m)
    _check(ccall(m.jac_p, Int64, (Int64, Ptr{Cdouble}, Ptr{Cdouble}), m.id, _ptr(x), _ptr(vals)), :jac)
    return vals
end

function NLPModels.hess_coord!(
    m::CNLPModel, x::AbstractVector{Float64}, y::AbstractVector{Float64},
    vals::AbstractVector{Float64}; obj_weight::Real = 1.0,
)
    @lencheck m.meta.nvar x
    @lencheck m.meta.ncon y
    @lencheck m.meta.nnzh vals
    increment!(m, :neval_hess)
    m.meta.nnzh == 0 && return vals
    _sync(m)
    _check(ccall(m.hess_p, Int64, (Int64, Ptr{Cdouble}, Ptr{Cdouble}, Cdouble, Ptr{Cdouble}),
                 m.id, _ptr(x), _ptr(y), Cdouble(obj_weight), _ptr(vals)), :hess)
    return vals
end

NLPModels.hess_coord!(m::CNLPModel, x::AbstractVector{Float64}, vals::AbstractVector{Float64};
                      obj_weight::Real = 1.0) =
    NLPModels.hess_coord!(m, x, m.zeroy, vals; obj_weight)

# y = A v for COO (rows, cols, vals), and for a lower triangle stored as COO.
function _coo_mul!(y, rows, cols, vals, v)
    fill!(y, 0.0)
    @inbounds for k in eachindex(vals)
        y[rows[k]] += vals[k] * v[cols[k]]
    end
    return y
end
function _sym_mul!(y, rows, cols, vals, v)
    fill!(y, 0.0)
    @inbounds for k in eachindex(vals)
        i, j, h = rows[k], cols[k], vals[k]
        y[i] += h * v[j]
        i == j || (y[j] += h * v[i])
    end
    return y
end

for (fn, inc) in ((:jprod_nln!, :neval_jprod_nln), (:jprod!, :neval_jprod))
    @eval function NLPModels.$fn(m::CNLPModel, x::AbstractVector{Float64}, v::AbstractVector{Float64},
                                 Jv::AbstractVector{Float64})
        @lencheck m.meta.nvar x v
        @lencheck m.meta.ncon Jv
        increment!(m, $(QuoteNode(inc)))
        NLPModels.jac_coord!(m, x, m.jbuf)
        return _coo_mul!(Jv, m.vjrows, m.vjcols, m.jbuf, v)
    end
end

for (fn, inc) in ((:jtprod_nln!, :neval_jtprod_nln), (:jtprod!, :neval_jtprod))
    @eval function NLPModels.$fn(m::CNLPModel, x::AbstractVector{Float64}, v::AbstractVector{Float64},
                                 Jtv::AbstractVector{Float64})
        @lencheck m.meta.nvar x Jtv
        @lencheck m.meta.ncon v
        increment!(m, $(QuoteNode(inc)))
        NLPModels.jac_coord!(m, x, m.jbuf)
        return _coo_mul!(Jtv, m.vjcols, m.vjrows, m.jbuf, v)
    end
end

function NLPModels.hprod!(
    m::CNLPModel, x::AbstractVector{Float64}, y::AbstractVector{Float64},
    v::AbstractVector{Float64}, Hv::AbstractVector{Float64}; obj_weight::Real = 1.0,
)
    @lencheck m.meta.nvar x v Hv
    @lencheck m.meta.ncon y
    increment!(m, :neval_hprod)
    NLPModels.hess_coord!(m, x, y, m.hbuf; obj_weight)
    return _sym_mul!(Hv, m.vhrows, m.vhcols, m.hbuf, v)
end

NLPModels.hprod!(m::CNLPModel, x::AbstractVector{Float64}, v::AbstractVector{Float64},
                 Hv::AbstractVector{Float64}; obj_weight::Real = 1.0) =
    NLPModels.hprod!(m, x, m.zeroy, v, Hv; obj_weight)

# ── solution writers (P_nwriters, P_writer_name, P_write_<name>): the model's own file
# formats, run on the host ──────────────────────────────────────────────────────────

# Arrays as host vectors (a device model's arrays are copied over).
_host(v::Vector{Float64}) = v
_host(v::AbstractVector) = Vector{Float64}(Array(v))

"""
    writers(m) -> Vector{Symbol}

The solution writers the library carries for this model; empty if none.
"""
function writers(m::CNLPModel)
    np = Libdl.dlsym(m.lib.handle, Symbol(m.prefix, "_nwriters"); throw_error = false)
    np === nothing && return Symbol[]
    fp = Libdl.dlsym(m.lib.handle, Symbol(m.prefix, "_writer_name"))
    return [Symbol(_copyout(fp, Int64(k))) for k in 0:(Int(ccall(np, Int64, ())) - 1)]
end

"""
    write_solution(m, writer, path, result)
    write_solution(m, writer, path, x, y, zl, zu; objective, status = "")

Write a solution with one of the library's writers ([`writers`](@ref)). `result` is a
solver result (MadNLP's, NLPModelsIpopt's) with `solution`, `multipliers`, `multipliers_L`,
`multipliers_U`, `objective` and `status`, in the NLPModels sign convention; the explicit
form takes `y`, `zl`, `zu` already in the cnlp convention. Device arrays are copied to the
host.
"""
function write_solution(m::CNLPModel, writer::Symbol, path::AbstractString,
                        x::AbstractVector, y::AbstractVector, zl::AbstractVector, zu::AbstractVector;
                        objective::Real, status::AbstractString = "")
    writer in writers(m) || throw(ArgumentError("`$(m.prefix)` has no writer `$writer`; it has $(writers(m))"))
    @lencheck m.meta.nvar x zl zu
    @lencheck m.meta.ncon y
    fp = Libdl.dlsym(m.lib.handle, Symbol(m.prefix, "_write_", writer))
    st = ccall(fp, Int64, (Int64, Cstring, Ptr{Cdouble}, Ptr{Cdouble}, Ptr{Cdouble}, Ptr{Cdouble}, Cdouble, Cstring),
               m.id, path, _host(x), _host(y), _host(zl), _host(zu), Cdouble(objective), status)
    st == 0 || throw(CNLPError("writer `$writer` of `$(m.prefix)` could not write $path (status $st)"))
    return path
end

function write_solution(m::CNLPModel, writer::Symbol, path::AbstractString, result)
    y, zl, zu = _to_cnlp_signs(m, result.multipliers, result.multipliers_L, result.multipliers_U)
    return write_solution(m, writer, path, result.solution, y, zl, zu;
                          objective = result.objective, status = string(result.status))
end

"""
    report_instance(m) -> String
    report_solution(m, result) -> String

The library's reports (cnlp.h, the reports tier): text about the instance (what it was built
from, its size), and about a solution (for an optimal power flow, the generation cost and the
constraint violations by group). `""` when the library has none. `result` is a solver result
as for [`write_solution`](@ref).
"""
function report_instance(m::CNLPModel)
    fp = Libdl.dlsym(m.lib.handle, Symbol(m.prefix, "_report_instance"); throw_error = false)
    return fp === nothing ? "" : _copyout(fp, m.id)
end

@doc (@doc report_instance)
function report_solution(m::CNLPModel, result)
    fp = Libdl.dlsym(m.lib.handle, Symbol(m.prefix, "_report_solution"); throw_error = false)
    fp === nothing && return ""
    x = _host(result.solution)
    y, zl, zu = map(_host, _to_cnlp_signs(m, result.multipliers, result.multipliers_L, result.multipliers_U))
    st = _status(result.status)
    f(buf, cap) = ccall(fp, Int64, (Int64, Ptr{Cdouble}, Ptr{Cdouble}, Ptr{Cdouble}, Ptr{Cdouble}, Cdouble, Cstring, Ptr{UInt8}, Int64),
                        m.id, x, y, zl, zu, Cdouble(result.objective), st, buf, cap)
    n = f(C_NULL, Int64(0))
    n <= 0 && return ""
    buf = Vector{UInt8}(undef, n)
    f(buf, n)
    return String(buf)
end

# Multiplier signs. A cnlp solution satisfies σ∇f + Jᵀy − zL + zU = 0 (σ = −1 when the model
# maximizes; formats/solution.md); NLPModels results satisfy ∇f + Jᵀy − zL + zU = 0. For a
# maximizing model all three are negated, which is its own inverse.
_to_cnlp_signs(m::CNLPModel, y, zl, zu) =
    m.meta.minimize ? (y, zl, zu) : (-Array(y), -Array(zl), -Array(zu))

# ── the standard solution format (cnlp-solution 0.2: formats/solution.md), written and
# read by libcnlpio (cnlpio.h), which the cnlp command and the Python cnlplib use too ─────

# Solver statuses (MadNLP, SolverCore) mapped to the solver-neutral ones.
const _STATUS = Dict(
    "SOLVE_SUCCEEDED" => "solved", "SOLVED_TO_ACCEPTABLE_LEVEL" => "acceptable",
    "INFEASIBLE_PROBLEM_DETECTED" => "infeasible", "DIVERGING_ITERATES" => "unbounded",
    "MAXIMUM_ITERATIONS_EXCEEDED" => "iteration_limit", "MAXIMUM_WALLTIME_EXCEEDED" => "time_limit",
    "first_order" => "solved", "acceptable" => "acceptable", "infeasible" => "infeasible",
    "unbounded" => "unbounded", "max_iter" => "iteration_limit", "max_time" => "time_limit",
)
_status(s) = get(_STATUS, string(s), "error")

# libcnlpio, installed with the cnlp command; CNLPIO_LIB names another build
const _CNLPIO = Ref{Ptr{Cvoid}}(C_NULL)
function _cnlpio(f::Symbol)
    if _CNLPIO[] == C_NULL
        path = get(ENV, "CNLPIO_LIB", joinpath(_home(), "lib", "libcnlpio." * Libdl.dlext))
        isfile(path) || throw(ArgumentError(
            "the standard solution file needs libcnlpio ($path), installed with the cnlp command: " *
            "curl -fsSL https://cnlplib.madsuite.org/install | sh"))
        _CNLPIO[] = Libdl.dlopen(path)
    end
    return Libdl.dlsym(_CNLPIO[], f)
end
function _cnlpio_check(rc, err)
    rc == 0 || throw(CNLPError(unsafe_string(pointer(err))))
    return nothing
end

# the standard file, with the model's named blocks (libcnlpio queries the library for them)
function _write_cnlp(m::CNLPModel, path::AbstractString, result)
    x = Vector{Float64}(_host(result.solution))
    y, zl, zu = map(v -> Vector{Float64}(_host(v)),
                    _to_cnlp_signs(m, result.multipliers, result.multipliers_L, result.multipliers_U))
    iters = hasproperty(result, :iter) ? Int64(result.iter) : Int64(-1)
    err = zeros(UInt8, 512)
    rc = ccall(_cnlpio(:cnlpio_write_solution), Int64,
               (Cstring, Ptr{Cvoid}, Cstring, Cstring, Int64, Int64, Int64, Int64,
                Ptr{Float64}, Ptr{Float64}, Ptr{Float64}, Ptr{Float64}, Float64, Cstring, Int64,
                Cstring, Cstring, Ptr{UInt8}, Int64),
               path, m.lib.handle, m.lib.path, m.prefix, m.id, m.meta.nvar, m.meta.ncon, Int64(m.meta.minimize),
               x, y, zl, zu, Float64(result.objective), _status(result.status), iters,
               "", string(result.status), err, Int64(length(err)))
    _cnlpio_check(rc, err)
    return path
end

# The writer the library names as its default for this model, or `nothing`.
function default_writer(m::CNLPModel)
    fp = Libdl.dlsym(m.lib.handle, Symbol(m.prefix, "_default_writer"); throw_error = false)
    fp === nothing && return nothing
    name = _copyout(fp, m.id)
    return isempty(name) ? nothing : Symbol(name)
end

"""
    write_solution(m, path, result; format = nothing)

Write a solution in the model's default format: the library's default writer if it
names one (e.g. a MATPOWER case), otherwise the standard cnlp-solution format (HDF5,
written by libcnlpio, which the cnlp command installs). `format` forces `:cnlp` (the
standard format) or one of
[`writers`](@ref).
"""
function write_solution(m::CNLPModel, path::AbstractString, result; format::Union{Nothing,Symbol} = nothing)
    f = format !== nothing ? format : something(default_writer(m), :cnlp)
    f === :cnlp || return write_solution(m, f, path, result)
    return _write_cnlp(m, path, result)
end

# ── readers: the model's own input formats (the readers tier) ─────────────────────

const _READER_KINDS = (:instance, :parameters, :start)

"""
    readers(lib, model::Symbol) -> Vector{Pair{Symbol,Symbol}}
    readers(m) -> Vector{Pair{Symbol,Symbol}}

The model's own input readers, as `name => kind` with kind `:instance`,
`:parameters` or `:start`; empty if the library carries none.
"""
function readers(lib::CLib, model::Symbol)
    np = Libdl.dlsym(lib.handle, Symbol(model, "_nreaders"); throw_error = false)
    np === nothing && return Pair{Symbol,Symbol}[]
    fn = Libdl.dlsym(lib.handle, Symbol(model, "_reader_name"))
    fk = Libdl.dlsym(lib.handle, Symbol(model, "_reader_kind"))
    return [Symbol(_copyout(fn, Int64(k))) => _READER_KINDS[ccall(fk, Int64, (Int64,), k) + 1]
            for k in 0:(Int(ccall(np, Int64, ())) - 1)]
end
readers(m::CNLPModel) = readers(m.lib, Symbol(m.prefix))

"""
    default_reader(lib, model::Symbol) -> Union{Symbol,Nothing}

The instance reader the model uses for a bare path, if it names one.
"""
function default_reader(lib::CLib, model::Symbol)
    fp = Libdl.dlsym(lib.handle, Symbol(model, "_default_reader"); throw_error = false)
    fp === nothing && return nothing
    name = _copyout(fp)
    return isempty(name) ? nothing : Symbol(name)
end

function _reader_of_kind(lib, prefix, name::Symbol, kind::Symbol)
    rs = readers(lib, Symbol(prefix))
    any(==(name => kind), rs) || throw(ArgumentError(
        "`$prefix` has no $kind reader `$name`; its readers are $(isempty(rs) ? "none" : rs)"))
    return nothing
end

function _instantiate_reader(lib::CLib, prefix::AbstractString, name::Symbol, path::String)
    _reader_of_kind(lib, prefix, name, :instance)
    fp = Libdl.dlsym(lib.handle, Symbol(prefix, "_new_from_", name))
    id = ccall(fp, Int64, (Cstring,), path)
    id > 0 || throw(CNLPError("`$(prefix)_new_from_$(name)` could not create an instance from $path"))
    return id
end

"""
    read_start(m, reader::Symbol, path) -> (; x0, y0, zl, zu)

A starting point read from the model's own file format by one of its start
readers, as host vectors, with the multipliers in the NLPModels sign convention
(converted from the cnlp one for a maximizing model) so they go straight to an
NLPModels solver. Use it to warm-start a solve, e.g. `madnlp(m; x0 = s.x0)` or by
copying into `m.meta.x0`.
"""
function read_start(m::CNLPModel, reader::Symbol, path::AbstractString)
    _reader_of_kind(m.lib, m.prefix, reader, :start)
    n, k = m.meta.nvar, m.meta.ncon
    x0, y0, zl, zu = zeros(n), zeros(k), zeros(n), zeros(n)
    fp = Libdl.dlsym(m.lib.handle, Symbol(m.prefix, "_start_from_", reader))
    _check(ccall(fp, Int64, (Int64, Cstring, Ptr{Cdouble}, Ptr{Cdouble}, Ptr{Cdouble}, Ptr{Cdouble}),
                 m.id, path, x0, y0, zl, zu), Symbol(m.prefix, "_start_from_", reader))
    y0, zl, zu = _to_cnlp_signs(m, y0, zl, zu)   # its own inverse
    return (; x0, y0, zl, zu)
end

"""
    read_start(m, path) -> (; x0, y0, zl, zu)

A starting point from a cnlp-solution file (another solve of this model, by `cnlp solve`,
Julia or Python), as [`read_start`](@ref)`(m, reader, path)` returns one.
"""
function read_start(m::CNLPModel, path::AbstractString)
    n, k = m.meta.nvar, m.meta.ncon
    x0, y0, zl, zu = zeros(n), zeros(k), zeros(n), zeros(n)
    err = zeros(UInt8, 512)
    rc = ccall(_cnlpio(:cnlpio_read_start), Int64,
               (Cstring, Int64, Int64, Ptr{Float64}, Ptr{Float64}, Ptr{Float64}, Ptr{Float64}, Ptr{UInt8}, Int64),
               path, n, k, x0, y0, zl, zu, err, Int64(length(err)))
    _cnlpio_check(rc, err)
    y0, zl, zu = _to_cnlp_signs(m, y0, zl, zu)   # its own inverse
    return (; x0, y0, zl, zu)
end

"""
    read_parameters!(m, reader::Symbol, path) -> m

Set the model's parameters from its own file format, with one of its parameter
readers. Live, like [`value!`](@ref).
"""
function read_parameters!(m::CNLPModel, reader::Symbol, path::AbstractString)
    _reader_of_kind(m.lib, m.prefix, reader, :parameters)
    fp = Libdl.dlsym(m.lib.handle, Symbol(m.prefix, "_set_from_", reader))
    _check(ccall(fp, Int64, (Int64, Cstring), m.id, path), Symbol(m.prefix, "_set_from_", reader))
    return m
end

# Compiled into the package image: the model API on the host storage type, and the traced
# statements of a first load and construction (precompile_statements.jl; a statement naming
# something a dependency no longer has is skipped).
let M = CNLPModel{Vector{Float64}, Vector{Int}}, V = Vector{Float64}, W = NamedTuple{(:obj_weight,), Tuple{Float64}}
    # the constructor for the usual argument lists: a library or registry name, a model, and
    # an integer size or a data-set name
    for L in (CLib, String), args in ((Int,), (Symbol, Int), (Symbol, Int, Int), (Symbol, String),
                                      (Symbol, String, String), (Symbol,), ())
        precompile(CNLPModel, (L, args...))
    end
    # named blocks and the library's reports
    for f in (variables, constraints, parameters), a in ((), (Symbol,), (String,))
        precompile(f, (M, a...))
    end
    precompile(value, (M, BlockRef)); precompile(value!, (M, BlockRef, V))
    precompile(report_instance, (M,))
    precompile(Core.kwcall, (NamedTuple{(:prefix,), Tuple{String}}, Type{CNLPModel}, CLib, Int))
    for (f, args) in (
        (NLPModels.obj, (M, V)), (NLPModels.grad, (M, V)), (NLPModels.grad!, (M, V, V)),
        (NLPModels.cons, (M, V)), (NLPModels.cons!, (M, V, V)), (NLPModels.cons_nln!, (M, V, V)),
        (NLPModels.jac_structure, (M,)), (NLPModels.hess_structure, (M,)),
        (NLPModels.jac_coord, (M, V)), (NLPModels.jac_coord!, (M, V, V)),
        (NLPModels.hess_coord, (M, V)), (NLPModels.hess_coord, (M, V, V)),
        (NLPModels.hess_coord!, (M, V, V)), (NLPModels.hess_coord!, (M, V, V, V)),
        (NLPModels.jprod, (M, V, V)), (NLPModels.jprod!, (M, V, V, V)),
        (NLPModels.jtprod, (M, V, V)), (NLPModels.jtprod!, (M, V, V, V)),
        (NLPModels.hprod, (M, V, V)), (NLPModels.hprod, (M, V, V, V)),
        (NLPModels.hprod!, (M, V, V, V)), (NLPModels.hprod!, (M, V, V, V, V)),
    )
        precompile(f, args)
        precompile(Core.kwcall, (W, typeof(f), args...))
    end
end

"""
    eval_statements(mod::Module, path) -> Int

Run the `precompile(...)` statements of a file traced with `--trace-compile` (one per line)
in `mod`, an empty module of the package or image being built, with every loaded package
bound there by name; a statement naming something that no longer exists is skipped.
Returns the number of statements that ran.
"""
function eval_statements(mod::Module, path::AbstractString)
    for (id, m) in Base.loaded_modules
        name = Symbol(id.name)
        isdefined(mod, name) || Core.eval(mod, :(const $name = $m))
    end
    n = 0
    for line in eachline(path)
        try
            Core.eval(mod, Meta.parse(line)); n += 1
        catch
        end
    end
    return n
end

module PrecompileStatements end
eval_statements(PrecompileStatements, joinpath(@__DIR__, "precompile_statements.jl"))

include("solver.jl")
include("precompile.jl")

end # module CNLPLib
