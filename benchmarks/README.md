# benchmarks/

Performance benchmarks for Firecracker, Docker, and Podman backends across three services (Cowrie, sshesame, nginx). Results are written as JSONL to `results/<mode>_<timestamp>/`.

## Running benchmarks

### Cowrie (SSH honeypot)

```bash
make benchmark-single       # one clone at a time, repeated
make benchmark-concurrent   # 5 clones spawned simultaneously
make benchmark-sustained    # long-running continuous load
make benchmark-phased       # progressive load: 1 -> 5 -> 10 -> 25 clones
make benchmark-all          # all four modes above in sequence
```

### sshesame (SSH emulator)

```bash
make benchmark-sshesame-single
make benchmark-sshesame-concurrent
make benchmark-sshesame-sustained
make benchmark-sshesame-phased
make benchmark-sshesame-all
```

### nginx (HTTP baseline)

```bash
make benchmark-nginx-single
make benchmark-nginx-concurrent
make benchmark-nginx-sustained
make benchmark-nginx-phased
make benchmark-nginx-all
```

### All services

```bash
make benchmark-all-services   # all three services, all modes
```

### T-Pot baseline

```bash
make tpot_setup       # pull T-Pot Cowrie image
make benchmark-tpot   # run T-Pot comparison benchmark
make tpot_teardown    # stop T-Pot container
```

## Modes

| Mode | Description |
|------|-------------|
| `single` | Spawn and teardown one clone repeatedly; measures median spawn time |
| `concurrent` | Spawn 5 clones simultaneously; measures contention and parallelism |
| `sustained` | Continuous load over several minutes; measures memory/CPU drift |
| `phased` | Ramp from 1 to 25 concurrent clones; measures scaling behaviour |

## Results

Each run writes output to `results/<mode>_<timestamp>/` containing JSONL files with `event` and `sample` records. Use the analysis suite to process them:

```bash
make analysis-all
```

See [analysis/README.md](../analysis/README.md) for details.
