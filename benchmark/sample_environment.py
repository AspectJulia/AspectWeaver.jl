"""Environment shared by local sample preparation and measurement."""
import os
from pathlib import Path


CONTROLLED_SETTINGS = {"JULIA_PKG_OFFLINE": "true", "JULIA_PKG_PRECOMPILE_AUTO": "0",
                       "JULIA_NUM_THREADS": "1", "OPENBLAS_NUM_THREADS": "1"}


def sample_environment(output, fallback_depot=None):
    depot = output / "depot"
    if os.pathsep in str(depot):
        raise RuntimeError("output depot must be one directory, without the depot separator")
    if fallback_depot is None:
        fallback = Path.home() / ".julia"
        if os.pathsep in str(fallback):
            raise RuntimeError("default fallback depot must be one directory, without the depot separator")
    else:
        if os.pathsep in str(fallback_depot):
            raise RuntimeError("--fallback-depot must be one directory, without the depot separator")
        fallback = Path(fallback_depot).resolve()
        if os.pathsep in str(fallback) or not fallback.is_dir():
            raise RuntimeError("--fallback-depot must resolve to one existing directory without the depot separator")
    env = os.environ.copy()
    env.update(JULIA_DEPOT_PATH=os.pathsep.join((str(depot), str(fallback))),
               **CONTROLLED_SETTINGS)
    return env


def environment_configuration(env):
    return {"schema_version": 1, "depot_paths": env["JULIA_DEPOT_PATH"].split(os.pathsep),
            **{key: env[key] for key in CONTROLLED_SETTINGS}}


def validate_environment(packet, env, explicit=False):
    if "sample_environment" not in packet:
        if explicit:
            raise RuntimeError("legacy fixed input: --fallback-depot requires fresh preparation in a new output directory")
        return
    config = packet["sample_environment"]
    expected = environment_configuration(env)
    if (not isinstance(config, dict) or config.keys() != expected.keys()
            or type(config.get("schema_version")) is not int or config["schema_version"] != 1
            or not isinstance(config.get("depot_paths"), list) or len(config["depot_paths"]) != 2
            or any(not isinstance(path, str) or not path for path in config["depot_paths"])
            or any(not isinstance(config.get(key), str) for key in CONTROLLED_SETTINGS)):
        raise RuntimeError("malformed sample_environment configuration (schema_version 1 required)")
    if config != expected:
        raise RuntimeError("sample_environment configuration differs; use the prepared effective configuration or fresh preparation")
