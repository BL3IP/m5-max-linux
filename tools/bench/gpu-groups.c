/*
 * How many workgroups can wait for each other? Every group checks in, then waits for the others, with a limit,
 * so a number that is too large ends the test instead of hanging the GPU.
 *   glslc gpu-groups.comp -o groups.spv && gcc -O2 -o gpu-groups gpu-groups.c -lvulkan && ./gpu-groups groups.spv
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vulkan/vulkan.h>
#define V(x) do { VkResult r_ = (x); if (r_) { fprintf(stderr, "%s: %d\n", #x, r_); exit(1); } } while (0)
int main(int c, char **v) {
	VkInstance in; V(vkCreateInstance(&(VkInstanceCreateInfo){ .sType = 1, .pApplicationInfo = &(VkApplicationInfo){ .sType = 0, .apiVersion = VK_API_VERSION_1_3 } }, 0, &in));
	uint32_t n = 1; VkPhysicalDevice pd; vkEnumeratePhysicalDevices(in, &n, &pd); VkPhysicalDeviceProperties pp; vkGetPhysicalDeviceProperties(pd, &pp); fprintf(stderr, "%s\n", pp.deviceName);
	float pr = 1; VkDevice d; V(vkCreateDevice(pd, &(VkDeviceCreateInfo){ .sType = 3, .queueCreateInfoCount = 1, .pQueueCreateInfos = &(VkDeviceQueueCreateInfo){ .sType = 2, .queueCount = 1, .pQueuePriorities = &pr } }, 0, &d)); VkQueue q; vkGetDeviceQueue(d, 0, 0, &q);
	VkBuffer b; V(vkCreateBuffer(d, &(VkBufferCreateInfo){ .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = 64, .usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT }, 0, &b)); VkMemoryRequirements mr; vkGetBufferMemoryRequirements(d, b, &mr);
	VkPhysicalDeviceMemoryProperties mp; vkGetPhysicalDeviceMemoryProperties(pd, &mp); uint32_t mt = 0; for (uint32_t i = 0; i < mp.memoryTypeCount; i++) if ((mr.memoryTypeBits >> i & 1) && (mp.memoryTypes[i].propertyFlags & 6) == 6) { mt = i; break; }
	VkDeviceMemory m; V(vkAllocateMemory(d, &(VkMemoryAllocateInfo){ .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = mr.size, .memoryTypeIndex = mt }, 0, &m)); vkBindBufferMemory(d, b, m, 0); uint32_t *p; vkMapMemory(d, m, 0, 64, 0, (void **)&p);
	FILE *f = fopen(v[1], "rb"); static uint32_t code[65536]; size_t cs = fread(code, 1, sizeof code, f); VkShaderModule sm; V(vkCreateShaderModule(d, &(VkShaderModuleCreateInfo){ .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = cs, .pCode = code }, 0, &sm));
	VkDescriptorSetLayout sl; V(vkCreateDescriptorSetLayout(d, &(VkDescriptorSetLayoutCreateInfo){ .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, .bindingCount = 1, .pBindings = &(VkDescriptorSetLayoutBinding){ 0, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT, 0 } }, 0, &sl));
	VkPipelineLayout pl; V(vkCreatePipelineLayout(d, &(VkPipelineLayoutCreateInfo){ .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, .setLayoutCount = 1, .pSetLayouts = &sl, .pushConstantRangeCount = 1, .pPushConstantRanges = &(VkPushConstantRange){ VK_SHADER_STAGE_COMPUTE_BIT, 0, 8 } }, 0, &pl));
	VkDescriptorPool dp; V(vkCreateDescriptorPool(d, &(VkDescriptorPoolCreateInfo){ .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, .maxSets = 1, .poolSizeCount = 1, .pPoolSizes = &(VkDescriptorPoolSize){ VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1 } }, 0, &dp)); VkDescriptorSet ds; V(vkAllocateDescriptorSets(d, &(VkDescriptorSetAllocateInfo){ .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, .descriptorPool = dp, .descriptorSetCount = 1, .pSetLayouts = &sl }, &ds));
	vkUpdateDescriptorSets(d, 1, &(VkWriteDescriptorSet){ .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = ds, .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, .pBufferInfo = &(VkDescriptorBufferInfo){ b, 0, 64 } }, 0, 0);
	VkCommandPool cp; V(vkCreateCommandPool(d, &(VkCommandPoolCreateInfo){ .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, .flags = 2 }, 0, &cp)); VkCommandBuffer cb; V(vkAllocateCommandBuffers(d, &(VkCommandBufferAllocateInfo){ .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = cp, .commandBufferCount = 1 }, &cb));
	for (int s = 0; s < 3; s++) { uint32_t lsz[] = { 32, 256, 1024 }; VkPipeline pi; V(vkCreateComputePipelines(d, 0, 1, &(VkComputePipelineCreateInfo){ .sType = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO, .stage = { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_COMPUTE_BIT, .module = sm, .pName = "main", .pSpecializationInfo = &(VkSpecializationInfo){ 1, &(VkSpecializationMapEntry){ 0, 0, 4 }, 4, &lsz[s] } }, .layout = pl }, 0, &pi));
		uint32_t lo = 0, hi = 0; for (uint32_t N = 16; N <= 65536; N *= 2) { hi = N; int ok = 1; for (int r = 0; r < 3 && ok; r++) {
#define RUN(N_, OK_) do { memset(p, 0, 64); uint32_t pc[2] = { N_, 400000 }; V(vkBeginCommandBuffer(cb, &(VkCommandBufferBeginInfo){ .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO })); vkCmdBindPipeline(cb, 1, pi); vkCmdBindDescriptorSets(cb, 1, pl, 0, 1, &ds, 0, 0); vkCmdPushConstants(cb, pl, VK_SHADER_STAGE_COMPUTE_BIT, 0, 8, pc); vkCmdDispatch(cb, N_, 1, 1); V(vkEndCommandBuffer(cb)); V(vkQueueSubmit(q, 1, &(VkSubmitInfo){ .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &cb }, 0)); V(vkQueueWaitIdle(q)); OK_ = p[1] == N_; } while (0)
				RUN(N, ok); } if (!ok) break; lo = N; }
		while (hi - lo > 8 && hi != lo && lo) { uint32_t mid = (lo + hi) / 2; int ok = 1; for (int r = 0; r < 3 && ok; r++) RUN(mid, ok); if (ok) lo = mid; else hi = mid; }
		printf("%u invocations per group: %u groups (%u threads) wait for each other\n", lsz[s], lo, lo * lsz[s]); fflush(stdout); }
	return 0; }
