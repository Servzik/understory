"""H21 part 2: what LoRA changes for the platform: trainable parameters, gradient traffic, checkpoint size and time.

A small transformer is first trained on one task, then adapted to a second task twice from the same weights: full
fine-tuning, and LoRA (W x + B A x, with W frozen). LoRA is written out here in ten lines rather than imported. CPU only.
"""
import copy
import io
import json
import time

import torch
import torch.nn as nn
import torch.nn.functional as F

torch.set_num_threads(8)
torch.manual_seed(0)
V, D, L, H, T = 64, 256, 4, 4, 32


class LoRA(nn.Module):
    def __init__(self, base, r, alpha):
        super().__init__()
        self.base, self.scale = base, alpha / r
        self.A = nn.Parameter(torch.randn(r, base.in_features) * 0.01)
        self.B = nn.Parameter(torch.zeros(base.out_features, r))          # zero: the adapted model starts unchanged

    def forward(self, x):
        return self.base(x) + F.linear(F.linear(x, self.A), self.B) * self.scale


class Block(nn.Module):
    def __init__(self):
        super().__init__()
        self.n1, self.n2 = nn.LayerNorm(D), nn.LayerNorm(D)
        self.qkv, self.proj = nn.Linear(D, 3 * D), nn.Linear(D, D)
        self.up, self.down = nn.Linear(D, 4 * D), nn.Linear(4 * D, D)

    def forward(self, x):
        b, t, _ = x.shape
        q, k, v = (z.view(b, t, H, D // H).transpose(1, 2) for z in self.qkv(self.n1(x)).chunk(3, -1))
        x = x + self.proj(F.scaled_dot_product_attention(q, k, v, is_causal=True).transpose(1, 2).reshape(b, t, D))
        return x + self.down(F.gelu(self.up(self.n2(x))))


class LM(nn.Module):
    def __init__(self):
        super().__init__()
        self.tok, self.pos = nn.Embedding(V, D), nn.Embedding(T, D)
        self.blocks, self.norm, self.head = nn.ModuleList(Block() for _ in range(L)), nn.LayerNorm(D), nn.Linear(D, V)

    def forward(self, x):
        h = self.tok(x) + self.pos.weight[:x.shape[1]]
        for b in self.blocks:
            h = b(h)
        return self.head(self.norm(h))


def batch(mult, g, n=64):
    """Each sequence counts upwards: next = (token x mult + 1) mod V. A different mult is a different task."""
    s = [torch.randint(0, V, (n, 1), generator=g)]
    for _ in range(T):
        s.append((s[-1] * mult + 1) % V)
    s = torch.cat(s, 1)
    return s[:, :-1], s[:, 1:]


def loss_on(m, mult, seed):
    with torch.no_grad():
        x, y = batch(mult, torch.Generator().manual_seed(seed), 256)
        return F.cross_entropy(m(x).reshape(-1, V), y.reshape(-1)).item()


def train(m, mult, steps, lr, seed):
    params = [p for p in m.parameters() if p.requires_grad]
    opt, g, t0 = torch.optim.AdamW(params, lr=lr), torch.Generator().manual_seed(seed), time.perf_counter()
    for _ in range(steps):
        x, y = batch(mult, g)
        opt.zero_grad()
        F.cross_entropy(m(x).reshape(-1, V), y.reshape(-1)).backward()
        opt.step()
    return opt, (time.perf_counter() - t0) / steps * 1000


def size(obj):
    b = io.BytesIO()
    torch.save(obj, b)
    return len(b.getvalue())


base = LM()
train(base, 5, 300, 1e-3, 1)
out = {"base_loss_task1": round(loss_on(base, 5, 99), 4), "base_loss_task2": round(loss_on(base, 13, 99), 4)}
for name in ("full", "lora"):
    m = copy.deepcopy(base)
    if name == "lora":
        for p in m.parameters():
            p.requires_grad = False
        for b in m.blocks:
            for a in ("qkv", "proj", "up", "down"):
                setattr(b, a, LoRA(getattr(b, a), r=8, alpha=16))
    n_train = sum(p.numel() for p in m.parameters() if p.requires_grad)
    opt, ms = train(m, 13, 300, 1e-3 if name == "full" else 5e-3, 2)
    weights = m.state_dict() if name == "full" else {k: v for k, v in m.state_dict().items() if k.endswith((".A", ".B"))}
    out[name] = {"trainable": n_train, "total": sum(p.numel() for p in m.parameters()), "loss_task2": round(loss_on(m, 13, 99), 4),
                 "loss_task1": round(loss_on(m, 5, 99), 4), "step_ms": round(ms, 1), "gradient_bytes_per_step": 4 * n_train,
                 "checkpoint_bytes": size({"model": weights, "opt": opt.state_dict()}), "weights_only_bytes": size(weights)}
    if name == "lora":                                # merging folds the adapter into the base weights for serving
        x, _ = batch(13, torch.Generator().manual_seed(5), 8)
        before = m(x)
        for b in m.blocks:
            for a in ("qkv", "proj", "up", "down"):
                l = getattr(b, a)
                l.base.weight.data += l.scale * l.B.data @ l.A.data
                setattr(b, a, l.base)
        out["merge_max_diff"] = (m(x) - before).abs().max().item()
print(json.dumps(out))
