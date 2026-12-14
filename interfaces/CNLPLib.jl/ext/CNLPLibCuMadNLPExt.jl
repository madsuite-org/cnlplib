"""
Precompiles a CuMadNLP solve of a `CNLPModel{CuVector}` (see src/precompile.jl), on a machine
whose GPU works at precompile time; elsewhere it compiles nothing.
"""
module CNLPLibCuMadNLPExt

using CNLPLib, CuMadNLP, CUDACore
using PrecompileTools: @setup_workload, @compile_workload

@setup_workload begin
    cx = Base.get_extension(CNLPLib, :CNLPLibCUDAExt)
    if cx !== nothing && CUDACore.functional()
        @compile_workload begin
            for fixed in (false, true)
                CuMadNLP.madnlp(cx._toy_device_model(; fixed); print_level = CuMadNLP.MadCore.ERROR)
            end
        end
    end
end

end # module
