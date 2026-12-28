#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
JET_ENV="${KRILL_JET_ENV:-@krill_jet}"

julia --project="${JET_ENV}" -e '
using Pkg
if Base.find_package("JET") === nothing
    Pkg.add("JET")
end
expected_entry = joinpath(abspath(ARGS[1]), "src", "Krill.jl")
if Base.find_package("Krill") != expected_entry
    Pkg.develop(PackageSpec(path = abspath(ARGS[1])))
end
using JET, Krill
rep = JET.report_package(Krill; toplevel_logger = nothing, target_modules = (Krill,))
reports = JET.get_reports(rep)
if !isempty(reports)
    println(rep)
    error("JET found $(length(reports)) issue(s) in Krill")
end
println("JET: 0 issues reported for Krill.")
' "${ROOT_DIR}"
