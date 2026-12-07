# Galaxy S8: Vulkan on the Mali-G71 through PanVK (HANDOFF-GPU.md §0.2e).
# Installed as /etc/profile.d/s8-panvk.sh; s8-desktop exports the same for
# the sway session. Without these, Vulkan apps fall back to llvmpipe (CPU).
# - PanVK refuses Bifrost v6 unless PAN_I_WANT_A_BROKEN_VULKAN_DRIVER=1.
# - PANVK_DEBUG=sync: without it, draws log DATA_INVALID_FAULT job faults
#   (about 1 frame in 8); with it there are none (~30 % slower).
export VK_ICD_FILENAMES=/usr/share/vulkan/icd.d/panfrost_icd.json
export PAN_I_WANT_A_BROKEN_VULKAN_DRIVER=1
export PANVK_DEBUG=sync
