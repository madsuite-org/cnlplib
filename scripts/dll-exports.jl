# The model symbols a Windows DLL exports, one per line.
#
#   julia scripts/dll-exports.jl LIB.dll MODELS
#
# Reads the PE export table of LIB.dll and prints each exported name of the form
# `<model>_<anything>` for a model listed in the MODELS file (one per line). The runtime's
# own exports (jl_*, cnlp_abi_version, ...) are left out. scripts/assemble-chunks.sh uses
# it to forward a model's symbols from the joined library to its chunk.
dll, modelsfile = ARGS
models = Set(filter(!isempty, strip.(readlines(modelsfile))))
b = read(dll)
u16(o) = Int(ltoh(reinterpret(UInt16, b[(o + 1):(o + 2)])[1]))
u32(o) = Int(ltoh(reinterpret(UInt32, b[(o + 1):(o + 4)])[1]))
pe = u32(0x3c)
b[(pe + 1):(pe + 4)] == UInt8['P', 'E', 0, 0] || error("$dll: not a PE file")
coff = pe + 4
nsections, optsize = u16(coff + 2), u16(coff + 16)
opt = coff + 20
magic = u16(opt)
ddir = opt + (magic == 0x20b ? 112 : magic == 0x10b ? 96 : error("$dll: optional header magic $magic"))
exprva = u32(ddir)
exprva == 0 && error("$dll: no export table")
sections = [(va = u32(s + 12), size = max(u32(s + 8), u32(s + 16)), raw = u32(s + 20))
            for s in (opt + optsize) .+ 40 .* (0:(nsections - 1))]
function off(rva)
    for s in sections
        s.va <= rva < s.va + s.size && return rva - s.va + s.raw
    end
    error("$dll: RVA $rva is in no section")
end
cstr(o) = String(b[(o + 1):(findnext(==(0x00), b, o + 1) - 1)])
ed = off(exprva)
nnames, names = u32(ed + 24), off(u32(ed + 32))
for i in 0:(nnames - 1)
    name = cstr(off(u32(names + 4i)))
    any(j -> name[1:(j - 1)] in models, findall('_', name)) && println(name)
end
