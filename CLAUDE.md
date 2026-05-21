# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Overview

This repository contains a single Bash script (`loggibud_setup.sh`) that automates the setup of [LoggiBUD](https://github.com/loggi/loggibud) — Loggi's Benchmark for Urban Deliveries. It clones the upstream repo, creates a Python venv, and initializes an OSRM routing server via Docker.

## Commands

```bash
# Check prerequisites (git, python3, pip3, docker, curl, unzip)
./loggibud_setup.sh check

# Full setup: clone repo, create venv, download OSM (~500 MB), start OSRM
./loggibud_setup.sh prepare

# Download pre-built instances (RJ, DF, PA) from Google Cloud Storage
./loggibud_setup.sh download

# Generate instances for a specific city (requires OSRM running)
./loggibud_setup.sh generate <UF> <city-slug>
# Example: ./loggibud_setup.sh generate SP sao-paulo

# Full setup + download in one step
./loggibud_setup.sh all

# Show current status of repo, venv, OSRM container, and available instances
./loggibud_setup.sh status

# (Re)initialize only the OSRM server
./loggibud_setup.sh osrm
```

## Environment Variables

| Variable | Default | Description |
|---|---|---|
| `WORKDIR` | `$HOME/loggibud_workspace` | Root directory for all artifacts |
| `OSRM_PORT` | `5000` | Port for the OSRM routing server |

## Architecture

All logic lives in `loggibud_setup.sh`. Key paths derived from `WORKDIR`:

- `$WORKDIR/loggibud/` — cloned upstream repo (uses `thnery/loggibud` fork, not the original `loggi/loggibud`)
- `$WORKDIR/.venv/` — Python virtualenv; activate with `source $WORKDIR/.venv/bin/activate`
- `$WORKDIR/osrm/` — OSM PBF file and OSRM-processed graph files
- `$WORKDIR/loggibud/data/` — downloaded or generated delivery instances

The OSRM server runs as a Docker container named `loggibud-osrm` using image `osrm/osrm-backend:v5.24.0`. OSRM preprocessing (extract → partition → customize) is only done once; subsequent runs reuse existing files.

Instance generation calls `python -m loggibud.v1.instance_generation.generate` inside the cloned repo. The pipeline was calibrated for RJ, DF, and PA — other cities may require parameter tuning in `loggibud/v1/distances/` and `loggibud/v1/instance_generation/`.

## Prerequisites

`git`, `python3 >= 3.7`, `pip3`, `docker` (daemon must be running), `curl`, `unzip`.
