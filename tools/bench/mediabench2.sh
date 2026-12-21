#!/bin/bash
set -u
W=/var/tmp/media; O=~/m5bench/media; cd $W
FF="ffmpeg -hide_banner -nostdin -y -loglevel error"; VA="-vaapi_device /dev/dri/renderD128"
log() { echo -e "$*" | tee -a $O/results2.tsv; }; : > $O/results2.tsv
now() { date +%s.%N; }; el() { echo "$(now) - $1" | bc; }
frames() { ffprobe -v error -count_packets -select_streams v:0 -show_entries stream=nb_read_packets -of csv=p=0 "$1"; }
D0=$(sudo dmesg | wc -l)
# 10-bit source: y4m needs -strict -1 for yuv420p10le
[ -s s2160p10.y4m ] || $FF -f lavfi -i "testsrc2=s=3840x2160:r=30,noise=alls=8:allf=t,format=yuv420p10le" -t 5 -strict -1 s2160p10.y4m
enc() { n=$1 src=$2; shift 2; t=$(now); $FF "$@" "$n.mkv" 2>$O/$n.enc.err; rc=$?; e=$(el $t); f=$(frames $n.mkv 2>/dev/null); f=${f:-0}
  q=$($FF -loglevel info -i $n.mkv -i $src -lavfi "[0:v][1:v]psnr" -f null - 2>&1 | grep -oE "PSNR y:[0-9.]+" ); br=$(ffprobe -v error -show_entries format=bit_rate -of csv=p=0 $n.mkv)
  log "enc\t$n\trc=$rc\t$f frames\t$(echo "scale=1; $f/$e" | bc) fps\t$((${br:-0}/1000)) kb/s\t$q"; }
dec() { n=$1 fmt=$2; [ -s $n.mkv ] || { log "dec\t$n\tSKIP"; return; }
  $FF -hwaccel vaapi -hwaccel_output_format vaapi $VA -i $n.mkv -map 0:v:0 -vf "hwdownload,format=$fmt" -f framemd5 $n.hw.md5 2>$O/$n.dec.err
  $FF -hwaccel none -i $n.mkv -map 0:v:0 -vf "format=$fmt" -f framemd5 $n.sw.md5
  tot=$(grep -vc '^#' $n.sw.md5); same=$(paste -d' ' <(grep -v '^#' $n.sw.md5 | awk -F', *' '{print $6}') <(grep -v '^#' $n.hw.md5 | awk -F', *' '{print $6}') | awk '$1==$2' | wc -l)
  t=$(now); $FF -hwaccel vaapi -hwaccel_output_format vaapi $VA -i $n.mkv -f null - 2>/dev/null; eh=$(el $t)
  log "dec\t$n\t$same/$tot frames bit-exact\thw $(echo "scale=1; $tot/$eh" | bc) fps"; }
enc sw_h264_1080   s1080.y4m    -i s1080.y4m -c:v libopenh264 -b:v 20M
enc sw_vp9p2_2160  s2160p10.y4m -i s2160p10.y4m -c:v libvpx-vp9 -profile:v 2 -pix_fmt yuv420p10le -deadline realtime -cpu-used 8 -row-mt 1 -b:v 30M
enc sw_av1p10_2160 s2160p10.y4m -i s2160p10.y4m -c:v libsvtav1 -preset 10 -crf 35 -pix_fmt yuv420p10le
enc hw_hevc10_2160 s2160p10.y4m $VA -i s2160p10.y4m -vf format=p010,hwupload -c:v hevc_vaapi -profile:v main10 -b:v 40M
dec sw_h264_1080 nv12; dec sw_vp9p2_2160 p010le; dec sw_av1p10_2160 p010le; dec hw_hevc10_2160 p010le
# VBR vs CBR straight through V4L2 (driver default bitrate mode is VBR) vs the VA-API VBR run
enc v4l2_default_hevc s1080.y4m -i s1080.y4m -c:v hevc_v4l2m2m -b:v 10M
for f in rc_cbr_hevc rc_vbr_hevc v4l2_default_hevc; do log "md5\t$f\t$(md5sum < $f.mkv | cut -c1-12)\tmax-1s-kbps $(ffprobe -v error -select_streams v:0 -show_entries packet=size,pts_time -of csv=p=0 $f.mkv | awk -F, '{s[int($1)]+=$2} END{m=0; for(k in s) if(s[k]>m)m=s[k]; print int(m*8/1000)}')"; done
# concurrency limit: start 4 encodes, keep each error
for i in 1 2 3 4; do $FF $VA -i s2160.y4m -vf format=nv12,hwupload -c:v hevc_vaapi -b:v 40M par_$i.mkv 2>$O/par_$i.err & done; wait
for i in 1 2 3 4; do log "par4\t#$i\t$(frames par_$i.mkv 2>/dev/null) frames\t$(head -c 300 $O/par_$i.err | tr '\n' ' ')"; done; rm -f par_*.mkv
log "dmesg-new\t$(sudo dmesg | tail -n +$((D0+1)) | grep -ciE 'avd|ave|dart|iommu|timeout|fault|reset')"
sudo dmesg | tail -n +$((D0+1)) | grep -iE 'avd|ave|busy|instance|context' | tail -10 > $O/dmesg-new2.txt
echo MEDIA2_DONE
