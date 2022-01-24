# pinline

say you want eth0's 8 queue irqs on cpus 0, 2, 32 and 33.

```sh
./pinline.sh --dry-run --cpus 0,2,32-33 eth0
sudo ./pinline.sh --cpus 0,2,32-33 eth0
```

`eth0-TxRx-2` lands on cpu 32. so does `eth0-TxRx-6` since `6 % 4 == 2`.
same deal for `eth0-rx-2` and `eth0-tx-2` if the driver splits them.

omit `--cpus` to use the online cpu list. if a write fails, pinline tries to undo the earlier ones. `irqbalance` can still move irqs.

linux, bash + awk. `bash tests/pinline.sh` uses a fake `/proc` and `/sys`.
