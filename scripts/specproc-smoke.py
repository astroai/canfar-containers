"""Import smoke for the specproc image. One name per line on failure."""
import importlib
import sys

MODS = [
    "specutils",
    "specreduce",
    "pyspeckit",
    "spectres",
    "lmfit",
    "ppxf",
    "pysme",
    "fsps",
    "prospect",
    "sedpy",
    "synple",
    "synspec",
    "turbospectrum",
    "doppler",
    "thecannon",
    "fraunhofer",
    "roland",
    "starlyte",
    "moogpy",
    "pymoog",
    "astroARIADNE",
    "atlas_py",
    "synthe_py",
    "agama",
    "vice",
    "torch",
    "torchfits",
    "xmatcher",
    "torchgaiaxp",
    "payne_zero_atmosphere",
    "payne_zero_synthesis",
    "fitter",
    "linelist_calibration",
]


def _check_agama() -> str | None:
    try:
        import agama

        agama.Potential(type="Plummer", mass=1.0, scaleRadius=1.0)
    except Exception as exc:
        return f"agama: {exc.__class__.__name__}: {exc}"
    return None


def _check_vice() -> str | None:
    try:
        import vice

        vice.singlezone()
    except Exception as exc:
        return f"vice: {exc.__class__.__name__}: {exc}"
    return None


def _check_innterpol() -> str | None:
    """Weights are in the checkout (torch comes with Payne Zero)."""
    import pathlib

    root = pathlib.Path("/opt/astroai/iNNterpol")
    needed = (
        root / "2021-07-24-20:01:55.pth",
        root / "iNNterpol_MARCS",
        root / "iNNterpol_PHOENIX",
    )
    missing = [str(path) for path in needed if not path.exists()]
    if missing:
        return "innterpol: missing " + ", ".join(missing)
    return None


def _check_payne_zero() -> str | None:
    """Initializers load on CPU; the catalogs are the mount (a link here)."""
    import pathlib

    root = pathlib.Path("/opt/astroai/payne-zero/source_data_files")
    link = root / "source_catalogs"
    if not link.is_symlink() or str(link.readlink()) != "/specproc-data/payne-zero/source_catalogs":
        return f"payne-zero: {link} is not the /specproc-data link"
    try:
        from payne_zero_atmosphere.direct_abundance import load_direct_abundance_initializer

        load_direct_abundance_initializer(enable_experimental=True, device="cpu")
    except Exception as exc:
        return f"payne-zero: {exc.__class__.__name__}: {exc}"
    return None


def main() -> int:
    bad: list[str] = []
    for name in MODS:
        try:
            importlib.import_module(name)
        except Exception as exc:
            bad.append(f"{name}: {exc.__class__.__name__}: {exc}")
    inn = _check_innterpol()
    if inn:
        bad.append(inn)
    for check in (_check_agama, _check_vice, _check_payne_zero):
        err = check()
        if err:
            bad.append(err)
    if bad:
        print("import failures:", file=sys.stderr)
        print("\n".join(bad), file=sys.stderr)
        return 1
    print("specproc smoke OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
