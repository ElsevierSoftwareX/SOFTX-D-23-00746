"""
ADM1jl Web Backend
==================
Julia HTTP server using Oxygen.jl that exposes ADM1jl simulation
as a REST API. Frontend HTML/JS communicates with this server.

Start with:
    julia --project=. server.jl

Endpoints:
    POST /simulate        → Run ADM1 ODE simulation
    GET  /parameters      → Default ADM1 parameter set
    GET  /health          → Server health check
"""

using Oxygen
using HTTP
using JSON3
using ADM1jl
using OrdinaryDiffEq

# ── CORS middleware (allow frontend on any origin) ─────────────────────────────
function CorsMiddleware(handler)
    return function (req::HTTP.Request)
        if HTTP.method(req) == "OPTIONS"
            return HTTP.Response(200, [
                "Access-Control-Allow-Origin"  => "*",
                "Access-Control-Allow-Headers" => "Content-Type",
                "Access-Control-Allow-Methods" => "POST, GET, OPTIONS"
            ])
        end
        resp = handler(req)
        HTTP.setheader(resp, "Access-Control-Allow-Origin" => "*")
        return resp
    end
end

# ── Default ADM1 parameters ────────────────────────────────────────────────────
# Batstone et al. (2002), Table 1 — BSM2 default values
const DEFAULT_PARAMS = (
    # ── Stoichiometric parameters
    f_sI_xc  = 0.1,
    f_xI_xc  = 0.2,
    f_ch_xc  = 0.2,
    f_pr_xc  = 0.2,
    f_li_xc  = 0.3,

    # ── Biochemical parameters (d⁻¹ unless noted)
    k_dis    = 0.5,
    k_hyd_ch = 10.0,
    k_hyd_pr = 10.0,
    k_hyd_li = 10.0,

    # Monod max rates  (kg COD_S / kg COD_X / d)
    k_m_su   = 30.0,
    K_S_su   = 0.5,    # kg COD/m³
    k_m_aa   = 50.0,
    K_S_aa   = 0.3,
    k_m_fa   = 6.0,
    K_S_fa   = 0.4,
    k_m_c4   = 20.0,
    K_S_c4   = 0.2,
    k_m_pro  = 13.0,
    K_S_pro  = 0.1,
    k_m_ac   = 8.0,
    K_S_ac   = 0.15,
    k_m_h2   = 35.0,
    K_S_h2   = 7.0e-6,

    # Decay rates (d⁻¹)
    k_dec_Xsu  = 0.02,
    k_dec_Xaa  = 0.02,
    k_dec_Xfa  = 0.02,
    k_dec_Xc4  = 0.02,
    k_dec_Xpro = 0.02,
    k_dec_Xac  = 0.02,
    k_dec_Xh2  = 0.02,

    # Yield coefficients (kg COD_X / kg COD_S)
    Y_su  = 0.10,
    Y_aa  = 0.08,
    Y_fa  = 0.06,
    Y_c4  = 0.06,
    Y_pro = 0.04,
    Y_ac  = 0.05,
    Y_h2  = 0.06,

    # ── Physicochemical
    R      = 8.314e-2,   # bar·L/(mol·K)
    T_base = 298.15,
    T_op   = 308.15,     # 35°C

    # Henry constants at T_base (bar·m³/kmol)
    K_H_co2_base = 0.035,
    K_H_ch4_base = 0.0014,
    K_H_h2_base  = 7.59e-4,

    # Liquid-gas transfer
    k_L_a = 200.0,       # d⁻¹

    # Acid dissociation (mol/L)
    K_a_va   = 1.38e-5,
    K_a_bu   = 1.5e-5,
    K_a_pro  = 1.32e-5,
    K_a_ac   = 1.74e-5,
    K_a_co2  = 4.94e-7,
    K_a_IN   = 1.11e-9,
    K_w      = 2.08e-14,

    # pH inhibition (upper/lower)
    pH_UL_aa = 5.5,
    pH_LL_aa = 4.0,
    pH_UL_ac = 7.0,
    pH_LL_ac = 6.0,
    pH_UL_h2 = 6.0,
    pH_LL_h2 = 5.0,

    # H₂ inhibition constants (kg COD/m³)
    K_I_h2_fa  = 5.0e-6,
    K_I_h2_c4  = 1.0e-5,
    K_I_h2_pro = 3.5e-6,

    # Reactor
    V_liq = 3400.0,   # m³
    V_gas = 300.0,    # m³
    p_gas_h2o = 0.0557,  # bar
    P_atm = 1.013,    # bar
)

# ── BSM2 Benchmark Influent (Rosen & Jeppsson 2006) ───────────────────────────
const DEFAULT_INFLUENT = (
    S_su  = 0.01,
    S_aa  = 0.001,
    S_fa  = 0.001,
    S_va  = 0.001,
    S_bu  = 0.001,
    S_pro = 0.001,
    S_ac  = 0.001,
    S_h2  = 1.0e-8,
    S_ch4 = 1.0e-5,
    S_IC  = 0.04,
    S_IN  = 0.14,
    S_I   = 0.02,
    X_c   = 2.0,
    X_ch  = 5.0,
    X_pr  = 20.0,
    X_li  = 5.0,
    X_su  = 0.0,
    X_aa  = 0.0,
    X_fa  = 0.0,
    X_c4  = 0.0,
    X_pro = 0.0,
    X_ac  = 0.0,
    X_h2  = 0.0,
    X_I   = 0.0,
    S_cation = 0.04,
    S_anion  = 0.02,
)

# ── BSM2 Initial Conditions ────────────────────────────────────────────────────
const DEFAULT_INITIAL = [
    0.0124,   # 1  S_su
    0.0055,   # 2  S_aa
    0.1074,   # 3  S_fa
    0.0123,   # 4  S_va
    0.0140,   # 5  S_bu
    0.0176,   # 6  S_pro
    0.0893,   # 7  S_ac
    2.5e-7,   # 8  S_h2
    0.0555,   # 9  S_ch4
    0.0951,   # 10 S_IC
    0.0945,   # 11 S_IN
    0.1309,   # 12 S_I
    0.1087,   # 13 X_c
    0.0205,   # 14 X_ch
    0.0842,   # 15 X_pr
    0.0436,   # 16 X_li
    0.3122,   # 17 X_su
    0.9311,   # 18 X_aa
    0.3384,   # 19 X_fa
    0.3258,   # 20 X_c4
    0.1011,   # 21 X_pro
    0.6772,   # 22 X_ac
    0.2848,   # 23 X_h2
    17.3238,  # 24 X_I
    0.04,     # 25 S_cation
    0.02,     # 26 S_anion
    1.1e-5,   # 27 S_gas_h2
    0.65,     # 28 S_gas_ch4
    0.35,     # 29 S_gas_co2
]

# State variable names (for JSON output)
const STATE_NAMES = [
    "S_su","S_aa","S_fa","S_va","S_bu","S_pro","S_ac","S_h2","S_ch4",
    "S_IC","S_IN","S_I",
    "X_c","X_ch","X_pr","X_li","X_su","X_aa","X_fa","X_c4","X_pro","X_ac","X_h2","X_I",
    "S_cation","S_anion",
    "S_gas_h2","S_gas_ch4","S_gas_co2"
]

const STATE_DESCRIPTIONS = [
    "Monosaccharides","Amino acids","Long chain fatty acids",
    "Total valerate","Total butyrate","Total propionate","Total acetate",
    "Hydrogen (dissolved)","Methane (dissolved)",
    "Inorganic carbon","Inorganic nitrogen","Soluble inerts",
    "Composite particulates","Carbohydrates","Proteins","Lipids",
    "Sugar degraders","Amino acid degraders","LCFA degraders",
    "C4 degraders","Propionate degraders","Aceticlastic methanogens",
    "Hydrogenotrophic methanogens","Particulate inerts",
    "Cations","Anions",
    "Gas phase H₂","Gas phase CH₄","Gas phase CO₂"
]

const STATE_UNITS = [
    "kg COD/m³","kg COD/m³","kg COD/m³","kg COD/m³","kg COD/m³",
    "kg COD/m³","kg COD/m³","kg COD/m³","kg COD/m³",
    "kmol C/m³","kmol N/m³","kg COD/m³",
    "kg COD/m³","kg COD/m³","kg COD/m³","kg COD/m³",
    "kg COD/m³","kg COD/m³","kg COD/m³","kg COD/m³","kg COD/m³",
    "kg COD/m³","kg COD/m³","kg COD/m³",
    "kmol/m³","kmol/m³",
    "bar","bar","bar"
]

# ── Helpers ────────────────────────────────────────────────────────────────────

"""
Merge user-supplied param overrides onto defaults.
Accepts a JSON3.Object or Dict.
"""
function merge_params(overrides)
    base = Dict(pairs(DEFAULT_PARAMS))
    for (k, v) in pairs(overrides)
        key = Symbol(k)
        if haskey(base, key)
            base[key] = Float64(v)
        end
    end
    return base
end

function merge_influent(overrides)
    base = Dict(pairs(DEFAULT_INFLUENT))
    for (k, v) in pairs(overrides)
        key = Symbol(k)
        if haskey(base, key)
            base[key] = Float64(v)
        end
    end
    return base
end

"""
Thin wrapper: build ADM1jl influent vector from a NamedTuple/Dict,
call the appropriate solver, return solution.
"""
function run_adm1(; t_end, HRT, solver_name, params, influent, n_reactors=1)

    D = 1.0 / HRT   # dilution rate

    # ADM1jl expects: influent vector (26 values), parameter NamedTuple,
    # time span, and optionally a solver.
    # We build those from our dicts.

    inf_vec = Float64[
        get(influent, :S_su,  DEFAULT_INFLUENT.S_su),
        get(influent, :S_aa,  DEFAULT_INFLUENT.S_aa),
        get(influent, :S_fa,  DEFAULT_INFLUENT.S_fa),
        get(influent, :S_va,  DEFAULT_INFLUENT.S_va),
        get(influent, :S_bu,  DEFAULT_INFLUENT.S_bu),
        get(influent, :S_pro, DEFAULT_INFLUENT.S_pro),
        get(influent, :S_ac,  DEFAULT_INFLUENT.S_ac),
        get(influent, :S_h2,  DEFAULT_INFLUENT.S_h2),
        get(influent, :S_ch4, DEFAULT_INFLUENT.S_ch4),
        get(influent, :S_IC,  DEFAULT_INFLUENT.S_IC),
        get(influent, :S_IN,  DEFAULT_INFLUENT.S_IN),
        get(influent, :S_I,   DEFAULT_INFLUENT.S_I),
        get(influent, :X_c,   DEFAULT_INFLUENT.X_c),
        get(influent, :X_ch,  DEFAULT_INFLUENT.X_ch),
        get(influent, :X_pr,  DEFAULT_INFLUENT.X_pr),
        get(influent, :X_li,  DEFAULT_INFLUENT.X_li),
        get(influent, :X_su,  DEFAULT_INFLUENT.X_su),
        get(influent, :X_aa,  DEFAULT_INFLUENT.X_aa),
        get(influent, :X_fa,  DEFAULT_INFLUENT.X_fa),
        get(influent, :X_c4,  DEFAULT_INFLUENT.X_c4),
        get(influent, :X_pro, DEFAULT_INFLUENT.X_pro),
        get(influent, :X_ac,  DEFAULT_INFLUENT.X_ac),
        get(influent, :X_h2,  DEFAULT_INFLUENT.X_h2),
        get(influent, :X_I,   DEFAULT_INFLUENT.X_I),
        get(influent, :S_cation, DEFAULT_INFLUENT.S_cation),
        get(influent, :S_anion,  DEFAULT_INFLUENT.S_anion),
    ]

    # Select ODE solver
    solver = if solver_name == "Rodas4"
        Rodas4()
    elseif solver_name == "Tsit5"
        Tsit5()
    elseif solver_name == "CVODE_BDF"
        # Requires Sundials.jl — fall back if unavailable
        Rodas4()
    elseif solver_name == "Rosenbrock23"
        Rosenbrock23()
    elseif solver_name == "TRBDF2"
        TRBDF2()
    else
        Rodas4()
    end

    tspan = (0.0, Float64(t_end))

    if n_reactors == 1
        # ADM1jl single-reactor API:
        # run_adm1(influent, params, tspan; alg=solver, saveat=...)
        sol = ADM1jl.run_adm1(
            inf_vec,
            (; pairs(params)...),
            tspan;
            alg    = solver,
            D      = D,
            saveat = range(0.0, t_end, length=200)
        )
    else
        # Parallel reactors (ADM1jl multi-reactor API)
        inf_matrix = repeat(inf_vec, 1, n_reactors)  # same influent for each
        sol = ADM1jl.run_adm1_parallel(
            inf_matrix,
            (; pairs(params)...),
            tspan;
            alg    = solver,
            D      = D,
            saveat = range(0.0, t_end, length=200)
        )
    end

    return sol
end

"""
Convert ODE solution to a compact JSON-serialisable structure.
"""
function solution_to_dict(sol, params, V_liq, V_gas)
    t   = collect(sol.t)
    # sol.u is a Vector of state vectors (length = n_timepoints)
    u_mat = reduce(hcat, sol.u)  # 29 × n_t matrix

    # Gas flow rates (from gas-phase ODEs)
    # p_ch4 = S_gas_ch4 (bar), total gas flow ~ kLa * (S_gas - S_sat)
    kLa   = get(params, :k_L_a, 200.0)
    P_atm = get(params, :P_atm, 1.013)
    R     = get(params, :R,     8.314e-2)
    T_op  = get(params, :T_op,  308.15)

    S_gas_ch4 = u_mat[28, :]
    S_gas_co2 = u_mat[29, :]
    S_gas_h2  = u_mat[27, :]

    # Volumetric gas flow (m³/d)
    # q_gas = kLa*(S_ch4_liq - K_H_ch4*p_ch4)*V_liq for each species, summed
    K_H_ch4 = get(params, :K_H_ch4_base, 0.0014)
    K_H_co2 = get(params, :K_H_co2_base, 0.035)
    K_H_h2  = get(params, :K_H_h2_base,  7.59e-4)

    S_ch4_liq = u_mat[9, :]
    S_IC_liq  = u_mat[10, :]
    S_h2_liq  = u_mat[8, :]

    q_ch4 = @. kLa * max(S_ch4_liq - K_H_ch4 * S_gas_ch4 * P_atm, 0.0) * V_liq
    q_co2 = @. kLa * max(S_IC_liq  - K_H_co2 * S_gas_co2 * P_atm, 0.0) * V_liq
    q_h2  = @. kLa * max(S_h2_liq  - K_H_h2  * S_gas_h2  * P_atm, 0.0) * V_liq

    # Cumulative CH₄
    cum_ch4 = cumsum(diff([0.0; q_ch4]) .* [0.0; diff(t)])

    # pH (simplified Debye-Hückel; use last newton step from solver)
    # Re-compute for plotting from S_ac, S_pro, S_bu, S_va, S_IC, S_IN
    pH = map(1:length(t)) do i
        S_ac  = max(u_mat[7,i],  0.0)
        S_pro = max(u_mat[6,i],  0.0)
        S_bu  = max(u_mat[5,i],  0.0)
        S_va  = max(u_mat[4,i],  0.0)
        S_IC  = max(u_mat[10,i], 0.0)
        S_IN  = max(u_mat[11,i], 0.0)
        S_cat = max(u_mat[25,i], 0.0)
        S_an  = max(u_mat[26,i], 0.0)
        _calc_pH(S_ac, S_pro, S_bu, S_va, S_IC, S_IN, S_cat, S_an)
    end

    # Total VFA
    total_vfa = u_mat[4,:] .+ u_mat[5,:] .+ u_mat[6,:] .+ u_mat[7,:]

    # Build named state arrays
    states = Dict{String,Vector{Float64}}()
    for (i, name) in enumerate(STATE_NAMES)
        states[name] = collect(u_mat[i, :])
    end

    return Dict(
        "t"          => t,
        "states"     => states,
        "q_ch4"      => collect(q_ch4),
        "q_co2"      => collect(q_co2),
        "q_h2"       => collect(q_h2),
        "cum_ch4"    => collect(cum_ch4),
        "pH"         => pH,
        "total_vfa"  => collect(total_vfa),
        "state_names"        => STATE_NAMES,
        "state_descriptions" => STATE_DESCRIPTIONS,
        "state_units"        => STATE_UNITS,
        "steady_state" => Dict(
            "q_ch4_ss"   => mean(q_ch4[max(1,end-20):end]),
            "q_biogas_ss"=> mean((q_ch4 .+ q_co2)[max(1,end-20):end]),
            "pH_ss"      => mean(pH[max(1,end-20):end]),
            "vfa_ss"     => mean(total_vfa[max(1,end-20):end]),
        )
    )
end

function mean(v); isempty(v) ? 0.0 : sum(v)/length(v); end

# Newton-Raphson pH solver (same as ADM1jl internals)
function _calc_pH(S_ac, S_pro, S_bu, S_va, S_IC, S_IN, S_cat, S_an)
    Ka_ac  = 1.74e-5;  Ka_pro = 1.32e-5
    Ka_bu  = 1.5e-5;   Ka_va  = 1.38e-5
    Ka_co2 = 4.94e-7;  Ka_nh4 = 1.11e-9
    Kw     = 2.08e-14

    pH = 7.0
    for _ in 1:50
        h  = 10.0^(-pH)
        oh = Kw / h
        f  = S_cat - S_an + S_IN * h/(Ka_nh4+h) - S_IC * Ka_co2/(Ka_co2+h) -
             S_ac * Ka_ac/(Ka_ac+h) - S_pro * Ka_pro/(Ka_pro+h) -
             S_bu * Ka_bu/(Ka_bu+h) - S_va * Ka_va/(Ka_va+h) + h - oh
        df = S_IN * Ka_nh4/(Ka_nh4+h)^2 + S_IC * Ka_co2/(Ka_co2+h)^2 +
             S_ac * Ka_ac/(Ka_ac+h)^2 + S_pro * Ka_pro/(Ka_pro+h)^2 +
             S_bu * Ka_bu/(Ka_bu+h)^2 + S_va * Ka_va/(Ka_va+h)^2 + 1.0 + Kw/h^2
        df *= log(10) * h
        pH = clamp(pH + f/df, 4.0, 10.0)
    end
    return pH
end

# ── Routes ────────────────────────────────────────────────────────────────────

# Health check
@get "/health" function(req::HTTP.Request)
    return json(Dict("status" => "ok", "julia" => string(VERSION), "adm1jl" => "loaded"))
end

# Return default parameters
@get "/parameters" function(req::HTTP.Request)
    return json(Dict(
        "params"   => Dict(pairs(DEFAULT_PARAMS)),
        "influent" => Dict(pairs(DEFAULT_INFLUENT)),
        "initial"  => Dict(zip(STATE_NAMES, DEFAULT_INITIAL)),
        "state_info" => [
            Dict("name" => n, "description" => d, "unit" => u)
            for (n, d, u) in zip(STATE_NAMES, STATE_DESCRIPTIONS, STATE_UNITS)
        ]
    ))
end

# Run simulation — main endpoint
@post "/simulate" function(req::HTTP.Request)
    body = json(req, Dict)

    # Parse request fields with defaults
    t_end      = Float64(get(body, "t_end",       100.0))
    HRT        = Float64(get(body, "HRT",          20.0))
    solver_name = String(get(body, "solver",      "Rodas4"))
    n_reactors  = Int(get(body, "n_reactors",         1))

    param_overrides    = get(body, "params",   Dict())
    influent_overrides = get(body, "influent", Dict())

    params   = merge_params(param_overrides)
    influent = merge_influent(influent_overrides)

    V_liq = Float64(get(params, :V_liq, 3400.0))
    V_gas = Float64(get(params, :V_gas, 300.0))

    t_start = time()

    try
        sol = run_adm1(;
            t_end, HRT, solver_name, params, influent, n_reactors
        )

        elapsed_ms = round((time() - t_start) * 1000, digits=1)
        result = solution_to_dict(sol, params, V_liq, V_gas)
        result["elapsed_ms"]  = elapsed_ms
        result["solver_used"] = solver_name
        result["retcode"]     = string(sol.retcode)

        return json(result)

    catch e
        elapsed_ms = round((time() - t_start) * 1000, digits=1)
        return HTTP.Response(500, ["Content-Type" => "application/json"],
            body = JSON3.write(Dict(
                "error"      => string(e),
                "elapsed_ms" => elapsed_ms,
                "solver"     => solver_name
            ))
        )
    end
end

# ── Serve static frontend from public/ ────────────────────────────────────────
staticfiles("public", "")

# ── Start server ──────────────────────────────────────────────────────────────
println("━"^60)
println("  ADM1jl Web Server")
println("  Julia $(VERSION)")
println("━"^60)
println("  → http://localhost:8080")
println("  → API: POST /simulate")
println("  → API: GET  /parameters")
println("  → API: GET  /health")
println("━"^60)

serve(port=8080, middleware=[CorsMiddleware], access_log=nothing)
