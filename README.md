# ADM1jl Web GUI

Interactive web interface for the [ADM1jl](https://github.com/CourtA96/ADM1jl) Julia package.

## Stack

| Component | Technology |
|-----------|-----------|
| **ODE Solver** | ADM1jl + OrdinaryDiffEq.jl (Rodas4, Tsit5, TRBDF2…) |
| **HTTP Server** | [Oxygen.jl](https://github.com/OxygenFramework/Oxygen.jl) (Flask-style Julia web framework) |
| **Frontend** | Vanilla HTML/JS + Chart.js (served as static files by Julia) |
| **API** | REST JSON over HTTP |

## Quick Start

```bash
# 1. Clone / enter project
cd adm1_project

# 2. Install Julia dependencies (first time only)
julia --project=. -e 'using Pkg; Pkg.instantiate()'

# 3. Start the server
julia --project=. server.jl
```

Open **http://localhost:8080** in your browser.

> ⚡ First run is slow (Julia JIT compilation). Subsequent runs are fast.

## API Reference

### `GET /health`
Returns Julia version and ADM1jl status.

### `GET /parameters`
Returns the full default parameter set (BSM2 benchmark).

### `POST /simulate`
Run an ADM1 simulation.

**Request body:**
```json
{
  "t_end": 100,
  "HRT": 20,
  "solver": "Rodas4",
  "n_reactors": 1,
  "params": {
    "k_m_ac": 8.0,
    "K_S_ac": 0.15,
    "k_hyd_ch": 10.0,
    "T_op": 308.15
  },
  "influent": {
    "X_pr": 20.0,
    "X_li": 5.0,
    "S_IN": 0.14
  }
}
```

**Response:** Full time-series JSON with all 29 state variables, gas flows, pH, VFA, steady-state summary.

## GUI Features

- **Dashboard** — Key metrics (CH₄, biogas, pH, VFA) + 4 live charts
- **State Variables** — All 29 ADM1 state variables with initial/steady-state values
- **Biogas** — Gas phase composition, cumulative CH₄, H₂ partial pressure  
- **Process Flow** — ADM1 biochemical pathway diagram + substrate/inhibition charts
- **Backend** — API documentation + live health check

## Architecture

```
Browser (HTML/JS)
      │  POST /simulate  { params, influent, t_end, HRT, solver }
      ▼
Oxygen.jl HTTP Server  (server.jl, port 8080)
      │  ADM1jl.run_adm1(influent, params, tspan; alg=Rodas4())
      ▼
OrdinaryDiffEq.jl ODE Solver
      │  returns ODE solution (29 state variables × 200 time points)
      ▼
JSON response  →  Browser renders charts with Chart.js
```

## References

- Allen C, Mazanko A, Abdehagh N, Eberl HJ. *"A New ODE-Based Julia Implementation of the Anaerobic Digestion Model No. 1..."* Processes 2023; 11(7):1899. https://doi.org/10.3390/pr11071899
- Batstone DJ et al. *"The IWA Anaerobic Digestion Model No 1 (ADM1)"* Water Sci. Technol. 2002; 45(10):65–73.
