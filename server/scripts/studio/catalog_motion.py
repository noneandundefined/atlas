"""Visual similarity of the same CPU scenes used for delivery, sampled without typography."""

import numpy as np

from .scenes import draw

WIDTH = 108
# Conservative lower bound of the gap found on calibration clips. Test labels are never read here.
SIMILARITY_THRESHOLD = 0.15


def samples(plan, speed=1):
    frames = plan["frames"]
    indices = [0, 10, 20, 30, 40, 50, 59, frames // 2, plan["reveal"] + 5, frames - 16]
    return [draw(plan, min(frames - 1, round(t * speed)), WIDTH, text=False) for t in indices]


def grayscale(frames):
    return np.stack([np.asarray(x.convert("L").resize((27, 48)), dtype=float) for x in frames])


def _features(clip):
    # Centre on the action area so a common brand strip or empty margin cannot dominate.
    center = clip[:, 9:39, :]
    p25, p95 = np.percentile(center, [25, 95], axis=(1, 2), keepdims=True)
    mask = np.clip((center - p25) / np.maximum(8, p95 - p25), 0, 1)
    total = np.maximum(1, mask.sum(axis=(1, 2)))
    x = (mask.sum(axis=1) @ np.linspace(0, 1, mask.shape[2])) / total
    y = (mask.sum(axis=2) @ np.linspace(0, 1, mask.shape[1])) / total
    pose = np.stack((x, y, total / (mask.shape[1] * mask.shape[2])), axis=1)
    velocity = np.diff(pose, axis=0, prepend=pose[:1])
    movement = np.abs(np.diff(mask, axis=0, prepend=mask[:1])).mean(axis=(1, 2))
    cuts = movement > .22

    # Low-frequency DCT signs give a perceptual hash invariant to a constant light offset.
    def basis(n):
        return np.cos(np.pi / n * np.outer(np.arange(7), np.arange(n) + .5))

    dct = (basis(mask.shape[1]) @ mask @ basis(mask.shape[2]).T).reshape(len(mask), -1)[:, 1:]
    signature = dct > np.median(dct, axis=1, keepdims=True)
    return mask, signature, pose, velocity, cuts


def _aligned(left, right):
    left_mask, left_hash, left_pos, left_v, left_cuts = left
    right_mask, right_hash, right_pos, right_v, right_cuts = right
    silhouette = np.abs(left_mask[:, None] - right_mask[None, :]).mean(axis=(2, 3))
    hamming = (left_hash[:, None] != right_hash[None, :]).mean(axis=2)
    displacement = np.abs(left_pos[:, None] - right_pos[None, :]).mean(axis=2)
    velocity = np.abs(left_v[:, None] - right_v[None, :]).mean(axis=2)
    cuts = left_cuts[:, None] != right_cuts[None, :]
    costs = .45 * silhouette + .30 * hamming + .10 * displacement + .10 * velocity + .05 * cuts
    # Match at most one sample out of phase inside the intro. Final evidence is fixed.
    ix = np.arange(len(left_mask))
    shift = np.abs(ix[:, None] - ix[None, :])
    allowed = (shift == 1) & (ix[:, None] < 7) & (ix[None, :] < 7)
    values = np.where(allowed, costs + .02, np.where(shift == 0, costs, np.inf))
    return float((values.min(axis=0).mean() + values.min(axis=1).mean() + costs[-1, -1]) / 3)


def distance(left, right):
    primary = _features(left)
    return min(_aligned(primary, _features(test)) for test in (right, right[:, :, ::-1]))


def review(brief, facts, candidates, build):
    """Recreate compatible historical compositions at the new values, ignoring palette and numbers."""
    from .catalog import OPENINGS, fingerprint

    history = set(brief.get("published", [])) | set(brief.get("history", []))
    mascot = brief["mascot"]
    references = {}
    for candidate in candidates:
        name = candidate["mechanic"]
        for opening in range(len(OPENINGS)):
            key = fingerprint(name, facts, opening, mascot)
            if key in history:
                references[key] = grayscale(samples(build(name, opening)))

    accepted = []
    for candidate in candidates:
        clip = grayscale(samples(build(candidate["mechanic"], candidate["opening"])))
        distances = {key: distance(clip, reference) for key, reference in references.items()}
        closest = min(distances, key=distances.get, default=None)
        if closest and distances[closest] <= SIMILARITY_THRESHOLD:
            continue

        # A visible change is measured on the first two seconds, excluding all lettering.
        motion = float(np.abs(np.diff(clip[:7], axis=0)).mean())
        candidate["metrics"].update(intro_change=round(motion, 4), nearest=closest,
                                    distance=round(distances[closest], 4) if closest else None)
        candidate["id"] = chr(ord("A") + len(accepted))
        accepted.append(candidate)
        references[candidate["fingerprint"]] = clip
    return accepted
