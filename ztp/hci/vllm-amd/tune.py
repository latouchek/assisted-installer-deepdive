"""Finds the fastest routine of rocBLAS for each float16 product of the models of the lab, and writes the table that PyTorch (TunableOp) reads.
Run in the image, alone on the card, about 10 min: docs/19-card-swap.md. Without it vLLM gives 14 tokens/s instead of 48 for Qwen3-4B not compressed.
"""
import torch, torch.nn.functional as F
torch.cuda.tunable.set_max_tuning_duration(700)
# rows of the matrix, columns. Heads: Qwen3 4B, 8B, 14B, the only float16 product of a model in 4 bits; then the layers of Qwen3-4B not compressed
for n, k in ((151936, 2560), (151936, 4096), (151936, 5120), (6144, 2560), (2560, 4096), (19456, 2560), (2560, 9728)):
    w = torch.randn(n, k, device="cuda", dtype=torch.float16)
    for m in (1, 2, 4, 8, 16, 24, 32):      # sequences at once: the sizes that vLLM prepares with --max-num-seqs 32
        F.linear(torch.randn(m, k, device="cuda", dtype=torch.float16), w)
    print(n, k, flush=True); del w; torch.cuda.empty_cache()
