// SPDX-License-Identifier: GPL-2.0-only
/*
 * Copyright (c) 2019, 2021 The Linux Foundation. All rights reserved.
 * Copyright (c) 2023 Qualcomm Innovation Center, Inc. All rights reserved.
 */

#include <linux/err.h>
#include <linux/init.h>
#include <linux/kernel.h>
#include <linux/io.h>
#include <linux/of.h>
#include <linux/platform_device.h>
#include <linux/module.h>
#include <linux/reboot.h>
#include <linux/pm.h>
#include <linux/of_address.h>
#include <linux/of_platform.h>
#include <linux/nvmem-consumer.h>
#include <linux/panic_notifier.h>
#include <linux/regmap.h>

struct qcom_reboot_reason {
	struct device *dev;
	struct notifier_block reboot_nb;
	struct nvmem_cell *nvmem_cell;
	struct notifier_block panic_nb;
	struct notifier_block restart_nb;
	struct regmap *regmap;
	unsigned int reg;
	unsigned int shift;
	unsigned int mask;
	bool in_panic;
};

struct poweroff_reason {
	const char *cmd;
	unsigned char pon_reason;
};

#define XIAOMI_REBOOT_NORMAL 0x20
#define XIAOMI_REBOOT_PANIC 0x21
#define XIAOMI_REBOOT_LONG_PRESS 0x28

static const struct poweroff_reason reasons[] = {
	{ "recovery",			0x01 },
	{ "bootloader",			0x02 },
	{ "rtc",			0x03 },
	{ "dm-verity device corrupted",	0x04 },
	{ "dm-verity enforcing",	0x05 },
	{ "keys clear",			0x06 },
	{ "panic",			XIAOMI_REBOOT_PANIC },
	{}
};

static void write_atomic_reason(struct qcom_reboot_reason *reboot, u8 reason)
{
	int ret;

	ret = regmap_update_bits(reboot->regmap, reboot->reg, reboot->mask,
				 (unsigned int)reason << reboot->shift);
	if (ret)
		dev_err(reboot->dev, "cannot record reboot reason %#x: %d\n",
			reason, ret);
}

static int qcom_reboot_reason_reboot(struct notifier_block *this,
				    unsigned long event, void *ptr)
{
	struct qcom_reboot_reason *reboot = container_of(this,
		struct qcom_reboot_reason, reboot_nb);
	const char *cmd = ptr;
	const struct poweroff_reason *reason;
	u8 code = XIAOMI_REBOOT_NORMAL;

	if (READ_ONCE(reboot->in_panic) || event != SYS_RESTART)
		return NOTIFY_DONE;

	for (reason = reasons; cmd && reason->cmd; reason++) {
		if (!strcmp(cmd, reason->cmd)) {
			code = reason->pon_reason;
			break;
		}
	}

	if (reboot->regmap)
		write_atomic_reason(reboot, code);
	else if (code != XIAOMI_REBOOT_NORMAL && code != XIAOMI_REBOOT_PANIC)
		nvmem_cell_write(reboot->nvmem_cell, &code, sizeof(code));

	return NOTIFY_DONE;
}

static int qcom_reboot_reason_panic(struct notifier_block *this,
				   unsigned long event, void *ptr)
{
	struct qcom_reboot_reason *reboot = container_of(this,
		struct qcom_reboot_reason, panic_nb);

	WRITE_ONCE(reboot->in_panic, true);
	write_atomic_reason(reboot, XIAOMI_REBOOT_PANIC);
	return NOTIFY_DONE;
}

static int qcom_reboot_reason_restart(struct notifier_block *this,
				     unsigned long event, void *ptr)
{
	struct qcom_reboot_reason *reboot = container_of(this,
		struct qcom_reboot_reason, restart_nb);
	const char *cmd = ptr;

	if (!READ_ONCE(reboot->in_panic) && cmd && !strcmp(cmd, "lp_kthread"))
		write_atomic_reason(reboot, XIAOMI_REBOOT_LONG_PRESS);
	return NOTIFY_DONE;
}

static void put_supplier(void *data)
{
	put_device(data);
}

/* Resolve the real cell and its fast-I/O SPMI regmap before atomic callbacks. */
static int qcom_reboot_reason_get_cell(struct platform_device *pdev,
				     struct qcom_reboot_reason *reboot)
{
	struct device *dev = &pdev->dev;
	struct platform_device *supplier;
	struct device_node *cell, *sdam;
	u32 base, reg[2], bits[2];
	int index, ret;

	index = of_property_match_string(dev->of_node, "nvmem-cell-names",
					"restart_reason");
	if (index < 0)
		return index;
	cell = of_parse_phandle(dev->of_node, "nvmem-cells", index);
	if (!cell)
		return -EINVAL;
	sdam = of_get_parent(cell);
	ret = -EINVAL;
	if (!of_device_is_compatible(sdam, "qcom,spmi-sdam"))
		goto put_nodes;
	if (of_property_read_u32(sdam, "reg", &base) ||
	    of_property_read_u32_array(cell, "reg", reg, 2) ||
	    of_property_read_u32_array(cell, "bits", bits, 2))
		goto put_nodes;
	if (base > 0xff00 || reg[0] < 0x40 || reg[0] > 0xff ||
	    reg[1] != 1 || bits[0] != 1 || bits[1] != 7)
		goto put_nodes;
	supplier = of_find_device_by_node(sdam);
	if (!supplier) {
		ret = -EPROBE_DEFER;
		goto put_nodes;
	}
	ret = devm_add_action_or_reset(dev, put_supplier, &supplier->dev);
	if (ret)
		goto put_nodes;
	if (!supplier->dev.parent ||
	    !of_device_is_compatible(supplier->dev.parent->of_node,
				     "qcom,spmi-pmic") ||
	    of_property_read_bool(supplier->dev.parent->of_node,
				  "qcom,can-sleep")) {
		ret = -EINVAL;
		goto put_nodes;
	}
	reboot->regmap = dev_get_regmap(supplier->dev.parent, NULL);
	if (!reboot->regmap) {
		ret = -EPROBE_DEFER;
		goto put_nodes;
	}
	if (!device_link_add(dev, &supplier->dev, DL_FLAG_AUTOREMOVE_CONSUMER)) {
		ret = -ENOMEM;
		goto put_nodes;
	}
	reboot->reg = base + reg[0];
	reboot->shift = bits[0];
	reboot->mask = GENMASK(bits[0] + bits[1] - 1, bits[0]);
	ret = 0;
put_nodes:
	of_node_put(sdam);
	of_node_put(cell);
	return ret;
}

static int qcom_reboot_reason_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct qcom_reboot_reason *reboot;
	int ret;

	reboot = devm_kzalloc(dev, sizeof(*reboot), GFP_KERNEL);
	if (!reboot)
		return -ENOMEM;

	reboot->dev = dev;
	reboot->nvmem_cell = devm_nvmem_cell_get(dev, "restart_reason");
	if (IS_ERR(reboot->nvmem_cell))
		return dev_err_probe(dev, PTR_ERR(reboot->nvmem_cell),
				     "restart cell not ready\n");

	if (of_device_is_compatible(dev->of_node, "xiaomi,renoir-reboot-reason")) {
		ret = qcom_reboot_reason_get_cell(pdev, reboot);
		if (ret)
			return dev_err_probe(dev, ret, "atomic restart cell not ready\n");
	}

	reboot->reboot_nb.notifier_call = qcom_reboot_reason_reboot;
	reboot->reboot_nb.priority = 255;
	ret = register_reboot_notifier(&reboot->reboot_nb);
	if (ret)
		return ret;

	if (reboot->regmap) {
		reboot->restart_nb.notifier_call = qcom_reboot_reason_restart;
		/* Record the reason before the ps-hold restart handler. */
		reboot->restart_nb.priority = 201;
		ret = register_restart_handler(&reboot->restart_nb);
		if (ret)
			goto unregister_reboot;

		reboot->panic_nb.notifier_call = qcom_reboot_reason_panic;
		reboot->panic_nb.priority = INT_MAX;
		ret = atomic_notifier_chain_register(&panic_notifier_list,
						     &reboot->panic_nb);
		if (ret)
			goto unregister_restart;
	}

	platform_set_drvdata(pdev, reboot);
	return 0;

unregister_restart:
	unregister_restart_handler(&reboot->restart_nb);
unregister_reboot:
	unregister_reboot_notifier(&reboot->reboot_nb);
	return ret;
}

static void qcom_reboot_reason_remove(struct platform_device *pdev)
{
	struct qcom_reboot_reason *reboot = platform_get_drvdata(pdev);

	if (reboot->regmap) {
		atomic_notifier_chain_unregister(&panic_notifier_list, &reboot->panic_nb);
		unregister_restart_handler(&reboot->restart_nb);
	}
	unregister_reboot_notifier(&reboot->reboot_nb);
}

static const struct of_device_id of_qcom_reboot_reason_match[] = {
	{ .compatible = "xiaomi,renoir-reboot-reason" },
	{ .compatible = "qcom,reboot-reason" },
	{},
};
MODULE_DEVICE_TABLE(of, of_qcom_reboot_reason_match);

static struct platform_driver qcom_reboot_reason_driver = {
	.probe = qcom_reboot_reason_probe,
	.remove = qcom_reboot_reason_remove,
	.driver = {
		.name = "qcom-reboot-reason",
		.of_match_table = of_match_ptr(of_qcom_reboot_reason_match),
	},
};

module_platform_driver(qcom_reboot_reason_driver);

MODULE_DESCRIPTION("MSM Reboot Reason Driver");
MODULE_LICENSE("GPL");
