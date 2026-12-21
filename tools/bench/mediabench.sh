#!/bin/bash
# AVD/AVE functional + performance test through VA-API. Writes ~/m5bench/media/results.tsv
set -u
W=/var/tmp/media; O=~/m5bench/media; mkdir -p $W $O; cd $W; : > $O/results.tsv
FF="ffmpeg -hide_banner -nostdin -y -loglevel error"
VA="-vaapi_device /dev/dri/renderD128"
log() { echo -e "$*" | tee -a $O/results.tsv; }
now() { date +%s.%N; }
el() { echo "$(now) - $1" | bc; }
frames() { ffprobe -v error -count_packets -select_streams v:0 -show_entries stream=nb_read_packets -of csv=p=0 "$1"; }
D0=$(sudo dmesg | wc -l)
log "# kernel $(uname -r)  $(rpm -q libva-v4l2-request-avd avd-fw ffmpeg-free | tr '\n' ' ')"

# 1. sources (5 s, animated test pattern + temporal grain)
[ -f s1080.y4m ] || $FF -f lavfi -i "testsrc2=s=1920x1080:r=60,noise=alls=8:allf=t,format=yuv420p" -t 5 s1080.y4m
[ -f s2160.y4m ] || $FF -f lavfi -i "testsrc2=s=3840x2160:r=30,noise=alls=8:allf=t,format=yuv420p" -t 5 s2160.y4m
[ -f s2160p10.y4m ] || $FF -f lavfi -i "testsrc2=s=3840x2160:r=30,noise=alls=8:allf=t,format=yuv420p10le" -t 5 s2160p10.y4m

# 2. encodes: software references and hardware (AVE) streams; fps and quality vs source
enc() { n=$1 src=$2; shift 2; t=$(now); $FF "$@" "$n.mkv" 2>$O/$n.enc.err; rc=$?; e=$(el $t)
  f=$(frames $n.mkv 2>/dev/null); f=${f:-0}
  q=$($FF -loglevel info -i $n.mkv -i $src -lavfi "[0:v][1:v]ssim;[0:v][1:v]psnr" -f null - 2>&1 | grep -oE "(SSIM All:[0-9.]+|PSNR y:[0-9.]+|average:[0-9.inf]+)" | tr '\n' ' ')
  br=$(ffprobe -v error -show_entries format=bit_rate -of csv=p=0 $n.mkv)
  log "enc\t$n\trc=$rc\t$f frames\t$(echo "scale=1; $f/$e" | bc) fps\t$((${br:-0}/1000)) kb/s\t$q"; }
enc sw_h264_1080      s1080.y4m    -i s1080.y4m -c:v libopenh264 -profile:v high -b:v 20M
enc sw_vp9p0_2160     s2160.y4m    -i s2160.y4m -c:v libvpx-vp9 -deadline realtime -cpu-used 8 -row-mt 1 -b:v 30M
enc sw_vp9p2_2160     s2160p10.y4m -i s2160p10.y4m -c:v libvpx-vp9 -profile:v 2 -pix_fmt yuv420p10le -deadline realtime -cpu-used 8 -row-mt 1 -b:v 30M
enc sw_av1_2160       s2160.y4m    -i s2160.y4m -c:v libsvtav1 -preset 10 -crf 35
enc sw_av1p10_2160    s2160p10.y4m -i s2160p10.y4m -c:v libsvtav1 -preset 10 -crf 35 -pix_fmt yuv420p10le
enc hw_h264_1080      s1080.y4m    $VA -i s1080.y4m -vf format=nv12,hwupload -c:v h264_vaapi -profile:v high -b:v 20M
enc hw_h264_2160      s2160.y4m    $VA -i s2160.y4m -vf format=nv12,hwupload -c:v h264_vaapi -profile:v high -b:v 40M
enc hw_hevc_1080      s1080.y4m    $VA -i s1080.y4m -vf format=nv12,hwupload -c:v hevc_vaapi -b:v 15M
enc hw_hevc_2160      s2160.y4m    $VA -i s2160.y4m -vf format=nv12,hwupload -c:v hevc_vaapi -b:v 40M
enc hw_hevc10_2160    s2160p10.y4m $VA -i s2160p10.y4m -vf format=p010,hwupload -c:v hevc_vaapi -profile:v main10 -b:v 40M

# 3. rate control on AVE (1080p60 HEVC, 10 Mb/s target)
enc rc_cbr_hevc  s1080.y4m $VA -i s1080.y4m -vf format=nv12,hwupload -c:v hevc_vaapi -rc_mode CBR -b:v 10M -maxrate 10M
enc rc_vbr_hevc  s1080.y4m $VA -i s1080.y4m -vf format=nv12,hwupload -c:v hevc_vaapi -rc_mode VBR -b:v 10M -maxrate 20M
enc rc_cqp_hevc  s1080.y4m $VA -i s1080.y4m -vf format=nv12,hwupload -c:v hevc_vaapi -rc_mode CQP -qp 28
enc rc_bf_h264   s1080.y4m $VA -i s1080.y4m -vf format=nv12,hwupload -c:v h264_vaapi -profile:v high -bf 2 -b:v 10M

# 4. AVD decode: bit-exactness vs software, and speed (hw and sw)
dec() { n=$1 fmt=$2; [ -s $n.mkv ] || { log "dec\t$n\tSKIP (no stream)"; return; }
  $FF -hwaccel vaapi -hwaccel_output_format vaapi $VA -i $n.mkv -map 0:v:0 -vf "hwdownload,format=$fmt" -f framemd5 $n.hw.md5 2>$O/$n.dec.err
  $FF -hwaccel none -i $n.mkv -map 0:v:0 -vf "format=$fmt" -f framemd5 $n.sw.md5
  tot=$(grep -vc '^#' $n.sw.md5); same=$(paste -d' ' <(grep -v '^#' $n.sw.md5 | awk -F', *' '{print $6}') <(grep -v '^#' $n.hw.md5 | awk -F', *' '{print $6}') | awk '$1==$2' | wc -l)
  t=$(now); $FF -hwaccel vaapi -hwaccel_output_format vaapi $VA -i $n.mkv -f null - 2>/dev/null; eh=$(el $t)
  t=$(now); $FF -hwaccel none -threads 18 -i $n.mkv -f null - 2>/dev/null; es=$(el $t)
  log "dec\t$n\t$same/$tot frames bit-exact\thw $(echo "scale=1; $tot/$eh" | bc) fps\tsw(18 thr) $(echo "scale=1; $tot/$es" | bc) fps"; }
dec sw_h264_1080 nv12; dec hw_h264_2160 nv12; dec hw_hevc_1080 nv12; dec hw_hevc_2160 nv12; dec hw_hevc10_2160 p010le
dec sw_vp9p0_2160 nv12; dec sw_vp9p2_2160 p010le; dec sw_av1_2160 nv12; dec sw_av1p10_2160 p010le; dec rc_bf_h264 nv12

# 5. concurrency: N parallel 4K30 HEVC encodes and decodes, aggregate fps
for N in 1 2 4 8; do t=$(now)
  for i in $(seq $N); do $FF $VA -i s2160.y4m -vf format=nv12,hwupload -c:v hevc_vaapi -b:v 40M par_enc_$i.mkv 2>/dev/null & done; wait; e=$(el $t)
  ok=0; for i in $(seq $N); do [ "$(frames par_enc_$i.mkv 2>/dev/null)" = 150 ] && ok=$((ok+1)); done
  log "par-enc\t${N}x 4K30 HEVC\t$ok/$N complete\t$(echo "scale=1; $N*150/$e" | bc) fps total"
  t=$(now); for i in $(seq $N); do $FF -hwaccel vaapi -hwaccel_output_format vaapi $VA -i hw_hevc_2160.mkv -f null - 2>/dev/null & done; wait; e=$(el $t)
  log "par-dec\t${N}x 4K30 HEVC\t$(echo "scale=1; $N*150/$e" | bc) fps total"
done
rm -f par_enc_*.mkv

# 6. kernel log since start
log "dmesg-new\t$(sudo dmesg | tail -n +$((D0+1)) | grep -ciE 'avd|ave|dart|iommu|timeout|fault|reset')\tavd/ave/dart/iommu/timeout/fault/reset lines"
sudo dmesg | tail -n +$((D0+1)) | grep -iE 'avd|ave|dart|iommu|timeout|fault|reset' | tail -20 > $O/dmesg-new.txt
echo MEDIA_DONE
