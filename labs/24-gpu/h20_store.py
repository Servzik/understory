"""H20: does a restarted worker group form a process group again? Run under torchrun with --max-restarts 1.

Attempt 0 forms the group, then rank 1 exits with an error. Attempt 1 forms it again. With STORE=prefix the script builds
its own store handle and puts every attempt's keys under a separate prefix; otherwise it uses env://, the default.
"""
import datetime
import os
import sys
import time

import torch.distributed as dist

rank, world, attempt = (int(os.environ[k]) for k in ("RANK", "WORLD_SIZE", "TORCHELASTIC_RESTART_COUNT"))
limit = datetime.timedelta(seconds=15)
if os.environ.get("STORE") == "prefix":
    tcp = dist.TCPStore(os.environ["MASTER_ADDR"], int(os.environ["MASTER_PORT"]), is_master=False, timeout=limit)
    dist.init_process_group("gloo", store=dist.PrefixStore(f"attempt-{attempt}", tcp), rank=rank, world_size=world,
                            timeout=limit)
else:
    dist.init_process_group("gloo", timeout=limit)
dist.barrier()
if rank == 0:
    sys.stdout.write(f"FORMED attempt={attempt} port={os.environ['MASTER_PORT']}\n")
    sys.stdout.flush()
if attempt == 0:
    if rank == 1:
        os._exit(1)
    time.sleep(60)          # the agent stops the survivors
dist.destroy_process_group()
