#!/usr/bin/env python3
"""Calidad en Mac: EPE en subconjunto Sintel final y PSNR/SSIM en
tríos Vimeo-90K (semilla 7), GPU contra C y referencias."""
import argparse, io, os, struct, subprocess, tempfile, time
import numpy as np
import cv2
from PIL import Image
import pyarrow.parquet as pq

def read_flo(p):
    with open(p, "rb") as f:
        d = f.read()
    w, h = struct.unpack("<II", d[4:12])
    return np.frombuffer(d[12:], np.float32).reshape(h, w, 2).copy()

def psnr(a, b):
    d = ((a.astype(np.float64) - b) ** 2).mean()
    return 99.0 if d == 0 else 10 * np.log10(255.0 ** 2 / d)

def ssim(a, b):
    C1, C2 = (0.01 * 255) ** 2, (0.03 * 255) ** 2
    a = a.astype(np.float64); b = b.astype(np.float64)
    mu_a = cv2.GaussianBlur(a, (11, 11), 1.5)
    mu_b = cv2.GaussianBlur(b, (11, 11), 1.5)
    sa, sb = mu_a ** 2, mu_b ** 2
    sab = mu_a * mu_b
    va = cv2.GaussianBlur(a * a, (11, 11), 1.5) - sa
    vb = cv2.GaussianBlur(b * b, (11, 11), 1.5) - sb
    vab = cv2.GaussianBlur(a * b, (11, 11), 1.5) - sab
    s = ((2 * sab + C1) * (2 * vab + C2)) / ((sa + sb + C1) * (va + vb + C2))
    return s.mean()

def run(cmd, env=None):
    r = subprocess.run(cmd, env=env, capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"fallo {' '.join(cmd)}: {r.stderr[-300:]}")
    return r

def read_img_rgb(path):
    im = cv2.imread(path)
    if im is None:
        raise RuntimeError(f"no se pudo leer {path}")
    return im[..., ::-1].copy()

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--sintel", default="/tmp/flowdata/sintel")
    ap.add_argument("--vimeo", default="/tmp/flowdata/vimeo_p0.parquet")
    ap.add_argument("--oflow", default="/tmp/oflow")
    ap.add_argument("--oflow-interp", default="/tmp/oflow_interp")
    ap.add_argument("--flowmetal", default="/tmp/flowmetal")
    ap.add_argument("--metal", required=True)
    ap.add_argument("--out", default="/tmp/flowdata/quality.txt")
    ap.add_argument("--skip-sintel", action="store_true")
    ap.add_argument("--skip-vimeo", action="store_true")
    args = ap.parse_args()
    env = os.environ.copy()
    env["OFLOW_METAL"] = args.metal
    tmp = tempfile.mkdtemp(prefix="flowq_")
    out = []

    if not args.skip_sintel:
        base = args.sintel
        scenes = sorted(d for d in os.listdir(f"{base}/flow") if os.path.isdir(f"{base}/flow/{d}"))
        rows = []
        for sc in scenes:
            for fn in sorted(os.listdir(f"{base}/flow/{sc}")):
                if not fn.endswith(".flo"): continue
                i = int(fn[6:10])
                f0 = f"{base}/final/{sc}/frame_{i:04d}.png"
                f1 = f"{base}/final/{sc}/frame_{i+1:04d}.png"
                if not (os.path.exists(f0) and os.path.exists(f1)): continue
                g = read_flo(f"{base}/flow/{sc}/{fn}")
                h, w = g.shape[:2]
                im0 = read_img_rgb(f0); im1 = read_img_rgb(f1)
                a = f"{tmp}/a.rgb"; b = f"{tmp}/b.rgb"
                im0.tofile(a); im1.tofile(b)
                run([args.oflow, str(w), str(h), a, b, "medium",
                     f"{tmp}/cfx", f"{tmp}/cfy"], env)
                cfx = np.fromfile(f"{tmp}/cfx", np.float32).reshape(h, w)
                cfy = np.fromfile(f"{tmp}/cfy", np.float32).reshape(h, w)
                run([args.flowmetal, "flow", str(w), str(h), a, b, "medium",
                     f"{tmp}/gfx", f"{tmp}/gfy"], env)
                gfx = np.fromfile(f"{tmp}/gfx", np.float32).reshape(h, w)
                gfy = np.fromfile(f"{tmp}/gfy", np.float32).reshape(h, w)
                epe_c = np.sqrt(((np.stack([cfx, cfy], 2) - g) ** 2).sum(2)).mean()
                epe_g = np.sqrt(((np.stack([gfx, gfy], 2) - g) ** 2).sum(2)).mean()
                dx = np.abs(gfx - cfx); dy = np.abs(gfy - cfy)
                rows.append((sc, i, epe_c, epe_g, float(dx.mean() + dy.mean()) / 2.0,
                             float(np.maximum(dx, dy).max())))
                print(".", end="", flush=True)
        print()
        out.append("Sintel final (subconjunto; 4+ escenas), flujo medium, EPE px vs GT:")
        out.append("escena     par   C_epe  GPU_epe  |GPU-C|_L1/comp  max|dGPU-dC|")
        for r in rows:
            out.append(f"{r[0]:10s} {r[1]:04d}  {r[2]:6.3f} {r[3]:7.3f}  {r[4]:12.4f}  {r[5]:10.3f}")
        n = len(rows)
        out.append(f"PROMEDIO n={n}: C EPE {sum(r[2] for r in rows)/n:.3f} px | GPU EPE {sum(r[3] for r in rows)/n:.3f} px | |GPU-C| medio {sum(r[4] for r in rows)/n:.3f} px")
        scenes_used = sorted(set(r[0] for r in rows))
        out.append("escenas: " + ", ".join(scenes_used))
        out.append("")

    if not args.skip_vimeo:
        t = pq.read_table(args.vimeo)
        by = {}
        for r in t.to_pylist():
            by.setdefault(r["label"], []).append(r)
        full = sorted(l for l, v in by.items() if len(v) == 3)
        rng = np.random.RandomState(7)
        sel = rng.choice(full, 40, replace=False)
        triples = []
        for l in sel:
            ims = [np.array(Image.open(io.BytesIO(x["image"]["bytes"])).convert("RGB"))
                   for x in by[l]]
            triples.append((ims[0], ims[1], ims[2]))
        methods = ["blend", "C", "GPU", "mci", "aobmc"]
        acc = {m: [0.0, 0.0, 0.0] for m in methods}
        rows = []
        for idx, (a_im, gt, c_im) in enumerate(triples):
            w, h = a_im.shape[1], a_im.shape[0]
            bl = ((a_im.astype(np.int32) + c_im.astype(np.int32)) // 2).astype(np.uint8)
            a = f"{tmp}/ia.rgb"; b = f"{tmp}/ib.rgb"
            a_im.tofile(a); c_im.tofile(b)
            t0 = time.perf_counter()
            run([args.oflow, str(w), str(h), a, b, "medium",
                 f"{tmp}/fx", f"{tmp}/fy", f"{tmp}/bfx", f"{tmp}/bfy"], env)
            run([args.oflow_interp, str(w), str(h), a, b, f"{tmp}/fx", f"{tmp}/fy",
                 f"{tmp}/bfx", f"{tmp}/bfy", "0.5", f"{tmp}/cout.rgb"], env)
            tc = (time.perf_counter() - t0) * 1e3
            c_out = np.fromfile(f"{tmp}/cout.rgb", np.uint8).reshape(h, w, 3)
            t0 = time.perf_counter()
            run([args.flowmetal, "interp", str(w), str(h), a, b, "medium", "0.5",
                 f"{tmp}/gout.rgb"], env)
            tg = (time.perf_counter() - t0) * 1e3
            g_out = np.fromfile(f"{tmp}/gout.rgb", np.uint8).reshape(h, w, 3)
            r = {"blend": (psnr(bl, gt), ssim(bl, gt), 1.0),
                 "C": (psnr(c_out, gt), ssim(c_out, gt), tc),
                 "GPU": (psnr(g_out, gt), ssim(g_out, gt), tg)}
            for mode in ("mci", "aobmc"):
                raw = f"{tmp}/mi3.raw"
                with open(raw, "wb") as f:
                    f.write(a_im.astype(np.uint8).tobytes())
                    f.write(c_im.astype(np.uint8).tobytes())
                    f.write(a_im.astype(np.uint8).tobytes())
                cmd = ["ffmpeg", "-y", "-v", "error", "-f", "rawvideo", "-pix_fmt", "rgb24",
                       "-s", f"{w}x{h}", "-r", "30", "-i", raw, "-vf",
                       f"minterpolate=fps=60:mi_mode={'mci' if mode == 'mci' else 'mci:mc_mode=aobmc'}",
                       "-frames:v", "2", "-f", "rawvideo", "-pix_fmt", "rgb24", "-"]
                t0 = time.perf_counter()
                rr = subprocess.run(cmd, capture_output=True)
                tm = (time.perf_counter() - t0) * 1e3
                mid = rr.stdout[3 * w * h: 6 * w * h] if len(rr.stdout) >= 6 * w * h else b""
                if mid:
                    mi = np.frombuffer(mid, np.uint8).reshape(h, w, 3).copy()
                    r[mode] = (psnr(mi, gt), ssim(mi, gt), tm)
                else:
                    r[mode] = (0.0, 0.0, tm)
            for m in methods:
                for j in range(3): acc[m][j] += r[m][j]
            rows.append((idx, r))
            print(".", end="", flush=True)
        print()
        out.append("Vimeo-90K tríos random (semilla 7), shard p0 0000.parquet, 40 tríos, t=0.5:")
        out.append("metodo  PSNR_dB  SSIM   ms_medio")
        for m in methods:
            out.append(f"{m:6s}  {acc[m][0]/40:7.2f}  {acc[m][1]/40:7.4f}  {acc[m][2]/40:7.1f}")
        out.append("")
    txt = "\n".join(out) + "\n"
    with open(args.out, "w") as f:
        f.write(txt)
    print(txt)

if __name__ == "__main__":
    main()
