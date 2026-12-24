# Even volume

An extra sound output that plays quiet and loud sources equally loud (-18 LUFS, measured as in EBU R 128) and lets nothing get louder than -0.1 dBFS. It uses only packaged parts: PipeWire's filter chain and the LSP plugins.

```
sudo dnf install pipewire-module-filter-chain-lv2 lsp-plugins-lv2
sudo install -D -m 644 99-m5-volume.conf /etc/pipewire/pipewire.conf.d/99-m5-volume.conf    # then log out and in
sudo rm /etc/pipewire/pipewire.conf.d/99-m5-volume.conf                                     # remove it again
```

Choose "Even volume" in the sound settings when you want it. The speakers stay the default.

Measured on a MacBook Pro 14" with M5 Max: five sources from -35 to -8 LUFS came out within 0.1 dB of each other. Loud and soft parts within one source stay as they are. A quiet source needs about 4 seconds to reach its level. It should work on other computers with PipeWire too; on an x86 laptop the numbers were the same.
