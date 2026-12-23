#!/bin/bash
# GPU benchmarks: OpenCL compute peaks, offscreen GL and Vulkan scenes. Logs to ~/m5bench/gpu
cd ~/m5bench/gpu; D0=$(sudo dmesg | wc -l)
vulkaninfo 2>/dev/null > vulkaninfo.txt; echo "vk extensions: $(grep -cE '^\s+VK_[A-Za-z0-9_]+\s*:\s*extension revision' vulkaninfo.txt)"
for f in shaderFloat64 shaderInt64 shaderFloat16 shaderInt8 subgroupSizeControl rayQuery accelerationStructure meshShader taskShader cooperativeMatrix robustBufferAccess2 nullDescriptor sparseBinding sparseResidencyBuffer timelineSemaphore bufferDeviceAddress descriptorIndexing dynamicRendering synchronization2 transformFeedback geometryShader tessellationShader multiDrawIndirect shaderSubgroupExtendedTypes fragmentShadingRate shaderBufferInt64Atomics shaderSharedInt64Atomics shaderBufferFloat32AtomicAdd; do v=$(grep -m1 -E "^\s+$f\s*=" vulkaninfo.txt | awk '{print $3}'); echo -e "vkfeat\t$f\t${v:-absent}"; done
grep -E "subgroupSize|timestampPeriod|maxComputeSharedMemorySize|maxComputeWorkGroupInvocations|maxMemoryAllocationCount|maxImageDimension2D" vulkaninfo.txt | sort -u | head -8
echo "== clpeak"; timeout 600 clpeak 2>&1 | grep -vE "^\s*$" > clpeak.txt; grep -E "Global memory bandwidth|Single-precision|Half-precision|Double|Integer|Transfer|Kernel launch|float  |float16  |int  |enqueueWrite|enqueueRead|latency" clpeak.txt | head -40
echo "== glmark2 offscreen 1920x1080"; timeout 900 glmark2 --off-screen -s 1920x1080 2>&1 | tail -3
echo "== glmark2-es2 offscreen"; command -v glmark2-es2-wayland >/dev/null && echo skip
echo "== vkmark headless 1920x1080"; timeout 900 vkmark --winsys headless -s 1920x1080 2>&1 | tail -3
echo "dmesg-new $(sudo dmesg | tail -n +$((D0+1)) | grep -ciE 'agx|asahi|aurora.*gpu|fault|timeout|reset|hang')"
sudo dmesg | tail -n +$((D0+1)) | grep -iE 'agx|gpu|fault|timeout|reset|hang' | tail -10
echo GPU_DONE
