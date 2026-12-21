#!/bin/bash
# JPEG and ProRes engines through V4L2 (v4l2-ctl), checked against ffmpeg.
# Device nodes move between boots, so they are found by driver name.
# Buffer layout notes (1920x1080):
#   JPEG encoder, NV12 in:  Y 1080 rows, then UV, padded at the END to the driver's
#                           sizeimage (3118080 B); a short frame is never queued and
#                           the capture buffer comes back empty.
#   ProRes encoder, NV16/NV24 in: chroma follows the 1080 luma rows directly; pad at
#                           the end to sizeimage. Padding the luma to 1088 rows instead
#                           shifts the chroma plane.
#   JPEG output is full-range, so compare raw planes without range conversion.
# JPEG decode is only run one frame at a time: a looped decode (--stream-loop) can
# leave the JPEG DART timing out on kernels without the fix in aurora-silicon/linux#7243
# (#7238); jpeg-streamoff.sh tests that case.
set -u
W=/var/tmp/media; mkdir -p $W; cd $W
# node NAME [PLATFORM-DEVICE]: the first JPEG engine is 2281000000.jpeg.
node() { for d in /sys/class/video4linux/video*; do [ "$(cat $d/name)" = "$1" ] && readlink -f $d/device | grep -q "${2:-.}" && { echo /dev/${d##*/}; return; }; done; }
JENC=$(node apple-jpeg 2281000000); JDEC=$(node apple-jpeg-dec 2281000000); PENC=$(node apple-prores); PDEC=$(node apple-prores-decode)
FF="ffmpeg -nostdin -y -loglevel error"
psnr() { ffmpeg -nostdin -loglevel info -f rawvideo -s 1920x1080 -pix_fmt $1 -i $2 -f rawvideo -s 1920x1080 -pix_fmt $3 -i $4 -lavfi psnr -f null - 2>&1 | grep -oE "PSNR y:[0-9.inf]+ .*average:[0-9.inf]+"; }
size() { v4l2-ctl -d $1 --set-fmt-video-out=width=1920,height=1080,pixelformat=$2 --get-fmt-video-out | awk '/Size Image/{print $4}'; }
pad() { { cat $1; head -c $(( $2 - $(stat -c%s $1) )) /dev/zero; } > $3; }
m2m() { timeout 30 v4l2-ctl -d $1 "${@:4}" --stream-out-mmap --stream-mmap --stream-from=$2 --stream-to=$3 --stream-count=1 >/dev/null 2>&1; }
D0=$(sudo dmesg | wc -l)

# JPEG encode at two qualities, then hardware decode of an ffmpeg JPEG
$FF -f lavfi -i testsrc2=s=1920x1080:r=1 -frames:v 1 -pix_fmt nv12 -f rawvideo f.nv12
$FF -f rawvideo -s 1920x1080 -pix_fmt nv12 -i f.nv12 -f rawvideo -pix_fmt yuv420p src420.yuv
pad f.nv12 "$(size $JENC NV12)" fpad.nv12
for q in 75 95; do
	m2m $JENC fpad.nv12 j$q.jpg --set-ctrl=compression_quality=$q --set-fmt-video-out=width=1920,height=1080,pixelformat=NV12 --set-fmt-video=width=1920,height=1080,pixelformat=JPEG
	$FF -i j$q.jpg -f rawvideo -pix_fmt yuvj420p j$q.yuv
	echo -e "jpeg-enc\tq$q\t$(stat -c%s j$q.jpg) B\t$(psnr yuv420p j$q.yuv yuv420p src420.yuv)"
done
$FF -f rawvideo -s 1920x1080 -pix_fmt nv12 -i f.nv12 -q:v 2 sw.jpg
m2m $JDEC sw.jpg jdec.nv12 --set-fmt-video=pixelformat=NV12
$FF -i sw.jpg -pix_fmt nv12 -f rawvideo swdec.nv12
echo -e "jpeg-dec\tvs ffmpeg decode\t$(psnr nv12 jdec.nv12 nv12 swdec.nv12)"

# ProRes 422 family from NV16, 4444 family from NV24
$FF -f lavfi -i testsrc2=s=1920x1080:r=1 -frames:v 1 -pix_fmt yuv422p -f rawvideo src422.yuv
$FF -f rawvideo -s 1920x1080 -pix_fmt yuv422p -i src422.yuv -pix_fmt nv16 -f rawvideo f.nv16
pad f.nv16 "$(size $PENC NV16)" fpad.nv16
for p in 0 1 2 3; do
	m2m $PENC fpad.nv16 p$p.prores --set-ctrl=prores_profile=$p --set-fmt-video-out=width=1920,height=1080,pixelformat=NV16 --set-fmt-video=width=1920,height=1080,pixelformat=PRES
	$FF -f image2 -c:v prores -i p$p.prores -f rawvideo -pix_fmt yuv422p p$p.yuv
	echo -e "prores-enc\tprofile $p\t$(stat -c%s p$p.prores) B\t$(psnr yuv422p p$p.yuv yuv422p src422.yuv)"
done
$FF -f lavfi -i testsrc2=s=1920x1080:r=1 -frames:v 1 -pix_fmt yuv444p -f rawvideo src444.yuv
$FF -f rawvideo -s 1920x1080 -pix_fmt yuv444p -i src444.yuv -pix_fmt nv24 -f rawvideo f.nv24
pad f.nv24 "$(size $PENC NV24)" fpad.nv24
for p in 4 5; do
	m2m $PENC fpad.nv24 p$p.prores --set-ctrl=prores_profile=$p --set-fmt-video-out=width=1920,height=1080,pixelformat=NV24 --set-fmt-video=width=1920,height=1080,pixelformat=PRES
	$FF -f image2 -c:v prores -i p$p.prores -f rawvideo -pix_fmt yuv444p p$p.yuv
	echo -e "prores-enc\tprofile $p\t$(stat -c%s p$p.prores) B\t$(psnr yuv444p p$p.yuv yuv444p src444.yuv)"
done
for p in 0 3; do
	m2m $PDEC p$p.prores pdec$p.nv16 --set-fmt-video=pixelformat=NV16
	head -c $((1920*1080*2)) pdec$p.nv16 > pd$p.nv16
	echo -e "prores-dec\tprofile $p vs source\t$(psnr nv16 pd$p.nv16 yuv422p src422.yuv)"
done

# Throughput: one frame looped through v4l2-ctl. The output byte count shows the
# frames were really produced (an unqueued input finishes instantly with 0 bytes).
N=240
rate() { local s; s=$(date +%s.%N); timeout 120 v4l2-ctl -d $1 "${@:3}" --stream-out-mmap --stream-mmap --stream-from=$2 --stream-loop --stream-to=rate.out --stream-count=$N >/dev/null 2>&1; echo "$(echo "scale=1; $N/($(date +%s.%N)-$s)" | bc) fps, $(stat -c%s rate.out) B out"; }
echo -e "rate\tjpeg-enc q90 1080p\t$(rate $JENC fpad.nv12 --set-ctrl=compression_quality=90 --set-fmt-video-out=width=1920,height=1080,pixelformat=NV12 --set-fmt-video=width=1920,height=1080,pixelformat=JPEG)"
echo -e "rate\tprores-enc 422 HQ 1080p\t$(rate $PENC fpad.nv16 --set-ctrl=prores_profile=3 --set-fmt-video-out=width=1920,height=1080,pixelformat=NV16 --set-fmt-video=width=1920,height=1080,pixelformat=PRES)"
echo -e "rate\tprores-dec 422 HQ 1080p\t$(rate $PDEC p3.prores --set-fmt-video=pixelformat=NV16)"
echo -e "dmesg-new\t$(sudo dmesg | tail -n +$((D0+1)) | grep -iE 'jpeg|prores|dart|iommu' | tr '\n' ' ')"
