# Check a built library: every model it lists loads; fixed models and models sized by one
# integer are instantiated, evaluated, and (when the library has the device tier and a GPU
# is present) their device callbacks compared with the host ones. Nothing is solved.
#
#   julia scripts/check-library.jl LIBPATH [N]
#
# The cnlp ABI has no call that frees an instance, so a process holds every device instance
# it creates until it exits. A library of more than CNLP_CHECK_PART_SIZE models (default
# 100) is therefore checked in parts of about that many, each in its own process running this
# script with CNLP_CHECK_PART=k/P (the k-th, from 0, of P contiguous parts of the model list).
using Pkg
Pkg.activate(; temp = true)
# the device tier exists only for Linux x86_64 builds; elsewhere CUDA is not loaded at all
const WITH_CUDA = Sys.islinux() && Sys.ARCH === :x86_64
Pkg.add([Pkg.PackageSpec(url = "https://github.com/madsuite-org/cnlplib", subdir = "interfaces/CNLPLib.jl",
                         rev = get(ENV, "CNLPLIB_REV", "main")),
         Pkg.PackageSpec(name = "NLPModels"), (WITH_CUDA ? [Pkg.PackageSpec(name = "CUDA")] : [])...]; io = devnull)
using NLPModels, Libdl, CNLPLib
WITH_CUDA && @eval using CUDA

libpath = ARGS[1]
n = length(ARGS) >= 2 ? parse(Int, ARGS[2]) : 10
lib = CNLPLib.load(libpath)
@assert ccall(Libdl.dlsym(lib.handle, :cnlp_abi_version), Int64, ()) == 2 "not a cnlp 0.2 library"
gpu = WITH_CUDA && CUDA.functional()
rel(a, b) = maximum(abs, Array(a) .- b; init = 0.0) / max(1.0, maximum(abs, b; init = 0.0))
failed = String[]
models = CNLPLib.available_models(lib)
partspec = get(ENV, "CNLP_CHECK_PART", "")
np = cld(length(models), parse(Int, get(ENV, "CNLP_CHECK_PART_SIZE", "100")))
if isempty(partspec) && np > 1
    rc = 0
    for k in 0:(np - 1)
        cmd = addenv(`$(Base.julia_cmd()) --startup-file=no $(@__FILE__) $(ARGS)`, "CNLP_CHECK_PART" => "$k/$np")
        success(pipeline(cmd; stdout, stderr)) || (rc = 1)
    end
    flush(stdout); flush(stderr)
    ccall(:_exit, Cvoid, (Cint,), rc)
end
if !isempty(partspec)
    k, np = parse.(Int, split(partspec, '/'))
    0 <= k < np || error("CNLP_CHECK_PART=$partspec: need 0 <= k < P")
    m = length(models)
    models = models[(div(k * m, np) + 1):div((k + 1) * m, np)]
end
for model in models
    # P_argtype (copy-out): "" for a fixed model, else comma-separated `type|description`
    fp = Libdl.dlsym(lib.handle, Symbol(model, "_argtype"))
    buf = zeros(UInt8, 1024)
    len = ccall(fp, Int64, (Ptr{UInt8}, Int64), buf, length(buf))
    spec = String(buf[1:min(len, length(buf))])
    args = isempty(spec) ? () : (startswith(spec, "int|") && !occursin(',', spec)) ? (n,) : nothing
    if args === nothing
        println(rpad(string(model), 24), "loads (instance needs data; not evaluated)")
        continue
    end
    try
        h = CNLPModel(lib, model, args...)
        y = cos.(1:h.meta.ncon)
        evaluate(x) = (obj(h, x), grad(h, x), cons(h, x), jac_coord(h, x), hess_coord(h, x, y))
        finite(v) = all(isfinite, (v[1], Iterators.flatten(v[2:end])...))
        # Near x0 first, so the values do not depend on x0 being special. Some models are
        # defined only on part of the space (a log, a square root), and the perturbed point
        # can leave it; x0 itself is where a solver starts, so it is checked before failing.
        # Every point is projected onto the variable bounds, as a solver projects its start:
        # some start points lie outside their own bounds (NET4, STEENBRD), where a log or a
        # square root is undefined. A last, small point covers functions such as log(1 + t)
        # that are undefined at the start point but defined near the origin (LHAIFAM).
        l, u = h.meta.lvar, h.meta.uvar
        cands = (("", clamp.(h.meta.x0 .+ 0.1 .* sin.(1:h.meta.nvar), l, u)),
                 (", at x0", clamp.(h.meta.x0, l, u)),
                 (", at a small point", clamp.(0.01 .* sin.(1:h.meta.nvar), l, u)))
        msg = "nvar $(h.meta.nvar), ncon $(h.meta.ncon)"
        x, v, where_ = cands[1][2], nothing, ""
        for (w, xc) in cands
            vc = evaluate(xc)
            if finite(vc)
                x, v, where_ = xc, vc, w
                break
            end
        end
        v === nothing && error("non-finite values at x0, near it, and at a small point")
        msg *= where_
        f, g, c, J, H = v
        devp = Libdl.dlsym(lib.handle, Symbol(model, "_device"); throw_error = false)
        if gpu && devp !== nothing
            d = CNLPModel(lib, model, args...; backend = CUDABackend())
            X, Y = CuArray(x), CuArray(y)
            e = max(abs(obj(d, X) - f) / max(1, abs(f)), rel(grad(d, X), g), rel(cons(d, X), c),
                    rel(jac_coord(d, X), J), rel(hess_coord(d, X, Y), H))
            # Tolerance: 1e-8, or 10 times the host's own change under a rounding-level
            # perturbation of x, whichever is larger. An ill-conditioned evaluation (DALLASS:
            # a pump element next to an asin singularity) differs between any two correct
            # implementations by about that much; a well-conditioned one keeps 1e-8.
            sens = 0.0
            for k in 1:3
                xp = x .* (1 .+ (4 * eps()) .* sin.(k .+ (1:h.meta.nvar)))
                fp, gp, cp, Jp, Hp = evaluate(xp)
                sens = max(sens, abs(fp - f) / max(1, abs(f)), rel(gp, g), rel(cp, c), rel(Jp, J), rel(Hp, H))
            end
            tol = max(1e-8, 10 * sens)
            e <= tol || error("device differs from host: $e (tolerance $tol)")
            msg *= ", device vs host $(round(e; sigdigits = 2))"
        end
        println(rpad(string(model), 24), "ok: ", msg)
    catch err
        push!(failed, string(model))
        println(rpad(string(model), 24), "FAILED: ", sprint(showerror, err)[1:min(end, 300)])
    end
end
isempty(failed) || println("failed: ", join(failed, ", "))
# Leave without running exit hooks: after a bundled library (with its own Julia runtime)
# has been loaded, the host's exit-time GC has crashed intermittently (seen twice on Julia
# 1.12, in `temp_cleanup_atexit`), which would turn a passing check into a failure.
flush(stdout); flush(stderr)
ccall(:_exit, Cvoid, (Cint,), isempty(failed) ? 0 : 1)
