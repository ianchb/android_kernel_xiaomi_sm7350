load(":kleaf-scripts/dist.bzl", "define_dist", "select_output")
load("//common:modules.bzl", "get_gki_modules_list")
load("@bazel_skylib//rules:copy_file.bzl", "copy_file")
load("@bazel_skylib//rules:write_file.bzl", "write_file")
load("//vendor/xiaomi/sm7350:kleaf-scripts/msm_kernel_extensions.bzl", "define_extras", "export_init_boot_prebuilt", "get_vendor_ramdisk_binaries")
load("//vendor/xiaomi/sm7350:kleaf-scripts/dist.bzl", "copy_to_dist_dir")
load("//build/kernel/kleaf:hermetic_tools.bzl", "hermetic_genrule")
load(
    "//build/kernel/kleaf:kernel.bzl",
    "ddk_headers",
    "dtbo",
    "kernel_build_config",
    "kernel_images",
    "merged_kernel_uapi_headers",
    "super_image",
    "unsparsed_image",
)
load(":kleaf-scripts/avb_boot_img.bzl", "avb_sign_boot_image")
load(":kleaf-scripts/consolidate.bzl", "define_consolidated_kernel")
load(":kleaf-scripts/dtbs.bzl", "define_qcom_dtbs")
load(":kleaf-scripts/modules_unprotected.bzl", "get_unprotected_vendor_modules_list")
load(":kleaf-scripts/techpack_modules.bzl", "define_techpack_modules")
load(":kleaf-scripts/techpack_uapi_headers.bzl", "define_techpack_uapi_headers")
load(":qcom_libraries.bzl", "library_registry")
load(":qcom_modules.bzl", "registry")

def define_common_android_rules():
    write_file(
        name = "qcom_la_image_config",
        out = "la.image.config",
        content = [
            "KERNEL_DIR=common",
            "SOC_DIR=vendor/xiaomi/sm7350",
            "KERNEL_BINARY=Image",
            "DO_NOT_STRIP_MODULES=0",
            "",
        ],
    )

    kernel_build_config(
        name = "build.config.qcom.la.images",
        srcs = [
            # do not sort
            ":qcom_la_image_config",
            "//common:build.config.gki.aarch64",
        ],
    )

    define_consolidated_kernel()

def define_single_android_build(
        name,
        variant,
        config_fragment,
        base_kernel,
        build_img_opts = None,
        dtb_target = None,
        ddk_config_deps = None,
        implicit_config_fragment = None,
        config_path = None,
        module_lists_name = None,
        desktop_build = None):
    stem = "{}_{}".format(name, variant)
    module_lists_name = module_lists_name or name

    library_targets = library_registry.define_libraries(
        target_variant = stem,
        config_fragment = config_fragment,
        base_kernel = base_kernel,
        ddk_config_deps = ddk_config_deps,
        implicit_config_fragment = implicit_config_fragment,
        config_path = config_path,
    )

    library_names = {}
    for t in library_targets:
        if t.startswith(stem + "_"):
            logical = t[len(stem) + 1:]
            library_names[logical] = t
        else:
            parts = t.split("/", 1)
            if len(parts) > 1:
                library_names[parts[1]] = t
            else:
                fail("Library target {} does not match stem {}_".format(t, stem))

    modules = registry.define_modules(
        stem,
        config_fragment,
        base_kernel,
        ddk_config_deps,
        implicit_config_fragment,
        config_path = config_path,
        library_names = library_names,
    )

    hermetic_genrule(
        name = "{}_vendor_dlkm_modules_list_generated".format(stem),
        srcs = [],
        outs = ["modules.list.vendor_dlkm.{}".format(stem)],
        cmd = """
          touch "$@"
          for module in {mod_list}; do
            basename "$$module".ko >> "$@"
          done
        """.format(mod_list = " ".join(modules)),
    )

    if dtb_target:
        dtb_list, dtbo_list, custom_dtbo_img_list = define_qcom_dtbs(
            stem = stem,
            target = dtb_target,
            defconfig = "//common:arch/arm64/configs/gki_defconfig",
            cmdline = build_img_opts.kernel_vendor_cmdline_extras if build_img_opts else [""],
        )
    else:
        dtb_list = None
        dtbo_list = None
        custom_dtbo_img_list = []

    native.alias(
        name = "{}_abl".format(stem),
        actual = "//bootable/bootloader/edk2:{}_abl".format(stem),
    )

    kernel_build_config(
        name = "{}_build_config".format(stem),
        srcs = [
            # do not sort
            ":qcom_la_image_config",
            "//common:build.config.gki.aarch64",
            "build.config.msm.common",
            "build.config.msm.perf",
        ],
    )

    if build_img_opts != None:
        board_cmdline_extras = " ".join(build_img_opts.board_kernel_cmdline_extras)

        if board_cmdline_extras:
            hermetic_genrule(
                name = "{}_extra_cmdline".format(stem),
                outs = ["board_extra_cmdline_{}".format(stem)],
                cmd = """
                    echo {} > "$@"
                """.format(board_cmdline_extras),
            )

        board_bc_extras = " ".join(build_img_opts.board_bootconfig_extras)

        if board_bc_extras:
            hermetic_genrule(
                name = "{}_extra_bootconfig".format(stem),
                outs = ["board_extra_bootconfig_{}".format(stem)],
                cmd = """
                    echo {} > "$@"
                """.format(board_bc_extras),
            )

    copy_file(
        name = "{}_system_dlkm_blocklist".format(stem),
        src = "modules-lists/modules.systemdlkm_blocklist.msm.{}".format(module_lists_name),
        out = "{}/system_dlkm.modules.blocklist".format(stem),
    )

    kernel_images(
        name = "{}_images".format(stem),
        kernel_modules_install = ":{}_modules_install".format(stem),
        kernel_build = "{}_dtb_build".format(stem),
        base_kernel_images = "{}_images".format(base_kernel),
        dtbo_srcs = [":{}_dtb_build/{}".format(stem, dtbo) for dtbo in dtbo_list] if dtbo_list else None,
        build_vendor_boot = True,
        build_vendor_kernel_boot = False,
        build_initramfs = True,
        build_dtbo = True,
        build_vendor_dlkm = True,
        dedup_dlkm_modules = True,  # removes system_dlkm modules from vendor_dlkm
        modules_list = "modules-lists/modules.list.msm.{}".format(module_lists_name),
        vendor_dlkm_modules_list = ":{}_vendor_dlkm_modules_list_generated".format(stem),
        system_dlkm_modules_blocklist = "modules-lists/modules.systemdlkm_blocklist.msm.{}".format(module_lists_name),
        vendor_dlkm_modules_blocklist = "modules-lists/modules.vendor_blocklist.msm.{}".format(module_lists_name),
        vendor_ramdisk_binaries = get_vendor_ramdisk_binaries(stem),
        deps = [
            "modules-lists/modules.list.msm.{}".format(module_lists_name),
            "modules-lists/modules.vendor_blocklist.msm.{}".format(module_lists_name),
            "modules-lists/modules.systemdlkm_blocklist.msm.{}".format(module_lists_name),
        ],
    )

    avb_sign_boot_image(
        name = "{}_avb_sign_boot_image".format(stem),
        artifacts = "{}_gki_artifacts".format(base_kernel),
        avbtool = "//prebuilts/kernel-build-tools:avbtool",
        key = "//tools/mkbootimg:gki/testdata/testkey_rsa4096.pem",
        props = [
            "com.android.build.boot.os_version:13",
            "com.android.build.boot.security_patch:2023-05-05",
        ],
        boot_partition_size = build_img_opts.boot_partition_size,
    )

    select_output(
        name = "{}_system_dlkm_image_file".format(stem),
        srcs = ["{}_images".format(base_kernel)],
        basename = "system_dlkm.flatten.ext4.img",
    )

    select_output(
        name = "{}_vendor_dlkm_image_file".format(stem),
        srcs = [":{}_images".format(stem)],
        basename = "vendor_dlkm.img",
    )

    super_image(
        name = "{}_super_image".format(stem),
        system_dlkm_image = ":{}_system_dlkm_image_file".format(stem),
        vendor_dlkm_image = ":{}_vendor_dlkm_image_file".format(stem),
        super_img_size = 0x22000000,
    )

    unsparsed_image(
        name = "{}_unsparsed_image".format(stem),
        src = "{}_super_image".format(stem),
        out = "super_unsparsed.img",
    )

    techpack_uapi_headers = define_techpack_uapi_headers(stem, base_kernel)

    hermetic_genrule(
        name = "{}_merge_msm_uapi_headers".format(stem),
        srcs = [
            # do not sort
            ":{}_merged_kernel_uapi_headers".format(stem),
            "msm_uapi_headers",
        ] + techpack_uapi_headers,
        tools = [":kleaf-scripts/prepare_userspace_headers.py"] + (
            [":kleaf-scripts/compat/linux/rmnet_data.h"] if stem == "lahaina_perf" else []
        ),
        outs = ["{}_kernel-uapi-headers.tar.gz".format(stem)],
        cmd = """
            mkdir -p intermediate_dir
            for file in $(SRCS)
            do
            tar xf $$file -C intermediate_dir
            done
        """ + ("""
            # adpl and netmgrd still link against the legacy librmnetctl ABI.
            cp $(location :kleaf-scripts/compat/linux/rmnet_data.h) intermediate_dir/usr/include/linux/
        """ if stem == "lahaina_perf" else "") + """
            python3 $(location :kleaf-scripts/prepare_userspace_headers.py) intermediate_dir
            tar czf $(OUTS) -C intermediate_dir usr/
            rm -rf intermediate_dir
        """,
    )

    if stem == "lahaina_perf":
        copy_file(
            name = "renoir_uapi_headers",
            src = ":{}_merge_msm_uapi_headers".format(stem),
            out = "renoir_uapi/kernel-uapi-headers.tar.gz",
        )
        define_dist(
            name = "renoir_uapi_headers_dist",
            data = [":renoir_uapi_headers"],
            destdir = "out/renoir/headers",
        )

    merged_kernel_uapi_headers(
        name = "{}_merged_kernel_uapi_headers".format(stem),
        kernel_build = ":{}_dtb_build".format(stem),
    )

    hermetic_genrule(
        name = "{}_tar_kernel_headers".format(stem),
        srcs = [
            # do not sort
            ":additional_msm_headers",
            "//common:all_headers",
        ],
        outs = ["{}_kernel-headers.tar.gz".format(stem)],
        cmd = """
            mkdir -p kernel-headers
            for file in $(SRCS)
            do
            cp -D $$file kernel-headers
            done
            tar czf $(OUTS) kernel-headers
            rm -rf kernel-headers
        """,
    )

    for dtbo_img in custom_dtbo_img_list:
        dtbo(
            name = "{}_{}_dtbo_image".format(stem, dtbo_img["name"]),
            srcs = [":{}_dtb_build/{}".format(stem, dtbo) for dtbo in dtbo_img["src"]] if dtbo_img["src"] else None,
            out = "{}/{}_dtbo.img".format(stem, dtbo_img["name"]),
            config_file = dtbo_img["config_file"],
            kernel_build = "{}_dtb_build".format(stem),
            tool = "mkdtboimg",
        )

    dist_data = [
        "{}_gki_artifacts".format(base_kernel),
        ":{}_modules_install".format(stem),
        "{}_dtb_build".format(stem),
        ":{}_images".format(stem),
        "{}_images".format(base_kernel),
        "{}_super_image".format(stem),
        "{}_unsparsed_image".format(stem),
        "{}_avb_sign_boot_image".format(stem),
        "{}_merge_msm_uapi_headers".format(stem),
        "{}_dtb_build_config".format(stem),
        "{}_tar_kernel_headers".format(stem),
        "{}_system_dlkm_blocklist".format(stem),
    ] + [
        ":{}/{}".format(stem, module)
        for module in modules
    ] + [
        ":{}_{}_dtbo_image".format(stem, dtbo_img["name"])
        for dtbo_img in custom_dtbo_img_list
    ]

    if desktop_build != None:
        dist_data.append(desktop_build)

    vendor_dlkm_module_unprotected_list = get_unprotected_vendor_modules_list(stem)
    vendor_unprotected_dlkm = " ".join(vendor_dlkm_module_unprotected_list)
    if vendor_unprotected_dlkm:
        write_file(
            name = "{}_vendor_dlkm_module_unprotectedlist".format(stem),
            out = "{}/vendor_dlkm.modules.unprotectedlist".format(stem),
            content = [vendor_unprotected_dlkm, ""],
        )
        dist_data.extend(["{}_vendor_dlkm_module_unprotectedlist".format(stem)])

    if build_img_opts != None:
        board_cmdline_extras = " ".join(build_img_opts.board_kernel_cmdline_extras)

        if board_cmdline_extras:
            dist_data.append("{}_extra_cmdline".format(stem))

        board_bc_extras = " ".join(build_img_opts.board_bootconfig_extras)

        if board_bc_extras:
            dist_data.append("{}_extra_bootconfig".format(stem))

    if stem == "lahaina_perf":
        hermetic_genrule(
            name = "renoir_system_modules",
            srcs = ["{}_images".format(base_kernel)],
            outs = ["renoir_system/" + mod.split("/")[-1] for mod in get_gki_modules_list("arm64")],
            cmd = """
                mkdir -p $(RULEDIR)/renoir_system
                for src in $(SRCS); do
                    case "$$src" in
                        */system_dlkm_staging_archive.tar.gz)
                            tar -xzf "$$src" -C $(RULEDIR)/renoir_system --strip-components=4 --wildcards './flatten/lib/modules/*.ko'
                            ;;
                    esac
                done
            """,
        )
        dist_data.extend([
            ":renoir_system_modules",
            "//vendor/xiaomi/sm7350-modules/nxp/opensource/driver:lahaina_perf_nxp-nci",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_adsp_loader_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_apr_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_bolero_cdc_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_hdmi_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_machine_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_mbhc_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_mius_iio",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_mmhardware_sysfs_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_native_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_pinctrl_lpi_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_pinctrl_wcd_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_platform_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_q6_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_q6_notifier_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_q6_pdr_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_rx_macro_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_snd_event_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_stub_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_swr_ctrl_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_swr_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_swr_dmic_legacy_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_swr_haptics_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_tfa98xx_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_tx_macro_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_va_macro_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_wcd937x_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_wcd937x_slave_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_wcd938x_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_wcd938x_slave_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_wcd9xxx_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_wcd_core_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_wsa883x_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/audio-kernel/legacy:lahaina_perf_wsa_macro_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/bt-kernel:lahaina_perf_bt_fm_slim",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/bt-kernel:lahaina_perf_btpower",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/bt-kernel:lahaina_perf_radio-i2c-rtc6226-qca",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/camera-kernel:lahaina_perf_camera",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/cvp-kernel:lahaina_perf_msm-cvp",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/dataipa:lahaina_perf_gsim",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/dataipa:lahaina_perf_ipam",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/dataipa:lahaina_perf_ipanetm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/datarmnet-ext/mem:lahaina_perf_rmnet_mem",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/datarmnet-ext/offload:lahaina_perf_offload",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/datarmnet-ext/shs:lahaina_perf_shs",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/datarmnet:lahaina_perf_rmnet_core",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/datarmnet:lahaina_perf_rmnet_ctl",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/display-drivers:lahaina_perf_msm_drm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/graphics-kernel:lahaina_perf_msm_kgsl",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/hwid:lahaina_perf_hwid",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/ir-spi:lahaina_perf_ir_spi",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/mm-drivers/msm_ext_display:lahaina_perf_msm_ext_display",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/mmrm-driver:lahaina_perf_msm-mmrm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/pm8008-regulator:lahaina_perf_pm8008_legacy",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/renoir-fastrpc:lahaina_perf_renoir_fastrpc",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/renoir-fingerprint:lahaina_perf_fpc1020_tee",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/ntsync:lahaina_perf_ntsync",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/renoir-ion:lahaina_perf_renoir_ion",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/renoir-subsystem-loader:lahaina_perf_renoir_subsystem_loader",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/renoir-thermal:lahaina_perf_mi_thermal_interface",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/securemsm-kernel:lahaina_perf_hdcp_qseecom_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/securemsm-kernel:lahaina_perf_qce50_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/securemsm-kernel:lahaina_perf_qcedev-mod_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/securemsm-kernel:lahaina_perf_qcrypto-msm_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/securemsm-kernel:lahaina_perf_qrng_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/securemsm-kernel:lahaina_perf_qseecom_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/securemsm-kernel:lahaina_perf_smcinvoke_dlkm",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/synx-kernel:lahaina_perf_synx-driver_synx",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/touch-drivers/focaltech_3658u:lahaina_perf_focaltech_3658u",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/touch-drivers/gt9897t:lahaina_perf_goodix_core",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/touch-drivers/gt9897t:lahaina_perf_goodix_ts_gesture",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/touch-drivers/gt9897t:lahaina_perf_goodix_ts_tools",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/touch-drivers/xiaomi:lahaina_perf_xiaomi_touch",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/video-driver/legacy:lahaina_perf_legacy_vidc",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/wlan/platform:lahaina_perf_cnss2",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/wlan/platform:lahaina_perf_cnss_nl",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/wlan/platform:lahaina_perf_cnss_plat_ipc_qmi_svc",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/wlan/platform:lahaina_perf_cnss_prealloc",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/wlan/platform:lahaina_perf_cnss_utils",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/wlan/platform:lahaina_perf_wlan_firmware_service",
            "//vendor/xiaomi/sm7350-modules/qcom/opensource/wlan/qcacld-3.0:lahaina_perf_qca_cld_qca6490",
        ])

    if stem == "lahaina_perf":
        define_dist(
            name = "{}_dist".format(stem),
            data = dist_data,
            destdir = "out/msm-kernel-{}-{}/dist".format(name, variant),
        )
    else:
        copy_to_dist_dir(
            name = "{}_dist".format(stem),
            visibility = ["//visibility:public"],
            data = dist_data,
            dist_dir = "out/msm-kernel-{}-{}/dist".format(name, variant),
            flat = True,
            log = "info",
            allow_duplicate_filenames = True,
            mode_overrides = {
                # do not sort
                "**/*.elf": "755",
                "**/vmlinux": "755",
                "**/Image": "755",
                "**/*.dtb*": "755",
                "**/LinuxLoader*": "755",
                "**/*": "644",
            },
        )



    define_techpack_modules(stem, name, variant)

    define_extras(stem, kbuild_config = base_kernel)

    export_init_boot_prebuilt(name, variant)

def define_android_build(
        name,
        configs,
        **kwargs):
    for (variant, options) in configs.items():
        define_single_android_build(
            name = name,
            variant = variant,
            **(options | kwargs)
        )

def define_typical_android_build(
        name,
        perf_config,
        consolidate_config,
        perf_kwargs = None,
        consolidate_kwargs = None,
        consolidate_build_img_opts = None,
        perf_build_img_opts = None,
        **kwargs):
    """Define a typical Android build target.

    Defines a typical Android build with two variants: one optimized for
    performance and another that has uses the debug(consolidate) kernel.

    Args:
      name: The name of this target.
      perf_config: The configuration to use when building the performance (GKI)
        build.
      consolidate_config: The configuration to use when building the
        consolidate (debug) build.
      perf_kwargs: Additional keyword arguments to pass to
        `define_single_android_build` when building the performance variant.
      consolidate_kwargs: Additional keyword arguments to pass to
        `define_single_android_build` when building the consolidate variant.
      **kwargs: Additional keyword arguments to pass to
        `define_single_android_build` for all variants.
    """

    if perf_kwargs == None:
        perf_kwargs = dict()
    if consolidate_kwargs == None:
        consolidate_kwargs = dict()

    # See b/370450569#comment34
    common_info = "{}_common_info".format(name)
    ddk_headers(
        name = common_info,
        kconfigs = [":kconfig.msm.generated"],
        defconfigs = [":{}_perf_defconfig".format(name)],
    )

    define_android_build(
        name,
        configs = {
            "perf": {
                "config_fragment": perf_config,
                "base_kernel": ":msm_kernel_build",
                "build_img_opts": perf_build_img_opts,
                "ddk_config_deps": [common_info],
            } | perf_kwargs,
            "consolidate": {
                "config_fragment": consolidate_config,
                "base_kernel": "//vendor/xiaomi/sm7350:kernel_aarch64_consolidate",
                "build_img_opts": consolidate_build_img_opts,
                "ddk_config_deps": [common_info],
                "implicit_config_fragment": perf_config,
            } | consolidate_kwargs,
        },
        dtb_target = name,
        **kwargs
    )
