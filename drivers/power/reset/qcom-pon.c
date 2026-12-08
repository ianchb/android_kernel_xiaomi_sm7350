// SPDX-License-Identifier: GPL-2.0
// Copyright (c) 2017-18 Linaro Limited

#include <linux/delay.h>
#include <linux/errno.h>
#include <linux/interrupt.h>
#include <linux/kernel.h>
#include <linux/log2.h>
#include <linux/module.h>
#include <linux/of.h>
#include <linux/of_platform.h>
#include <linux/platform_device.h>
#include <linux/reboot.h>
#include <linux/reboot-mode.h>
#include <linux/regmap.h>

#define PON_SOFT_RB_SPARE		0x8f

#define GEN1_REASON_SHIFT		2
#define GEN2_REASON_SHIFT		1

#define NO_REASON_SHIFT			0

#define PON_SUBTYPE			0x05
#define PON_SUBTYPE_GEN3_HLOS		0x09
#define PON_KPDPWR_S1_TIMER		0x40
#define PON_KPDPWR_RESIN_S1_TIMER	0x48
#define PON_S2_TIMER			1
#define PON_S2_TYPE			2
#define PON_S2_CTL			3
#define PON_S2_RESET_ENABLE		BIT(7)
#define PON_RESET_WARM			1
#define PON_RESET_HARD			7
#define PON_S2_MAX_MS			2000

struct pon_reset_config {
	struct regmap *regmap;
	struct device *dev;
	unsigned int base;
	unsigned int original[4];
};

static const unsigned int pon_reset_masks[] = {
	GENMASK(3, 0), GENMASK(2, 0), GENMASK(3, 0), PON_S2_RESET_ENABLE,
};

static const unsigned int pon_s1_delays_ms[] = {
	0, 32, 56, 80, 138, 184, 272, 408, 608, 904, 1352, 2048,
	3072, 4480, 6720, 10256,
};

struct pm8916_pon {
	struct device *dev;
	struct regmap *regmap;
	u32 baseaddr;
	struct reboot_mode_driver reboot_mode;
	long reason_shift;
};

static int pm8916_reboot_mode_write(struct reboot_mode_driver *reboot,
				    unsigned int magic)
{
	struct pm8916_pon *pon = container_of
			(reboot, struct pm8916_pon, reboot_mode);
	int ret;

	ret = regmap_update_bits(pon->regmap,
				 pon->baseaddr + PON_SOFT_RB_SPARE,
				 GENMASK(7, pon->reason_shift),
				 magic << pon->reason_shift);
	if (ret < 0)
		dev_err(pon->dev, "update reboot mode bits failed\n");

	return ret;
}

static irqreturn_t pmk8350_pon_bark_irq(int irq, void *data)
{
	/* The PMIC runs S2 independently. The IRQ just acknowledges S1. */
	return IRQ_HANDLED;
}

static int pmk8350_pon_write_reset(struct pon_reset_config *reset,
				  const unsigned int values[4])
{
	unsigned int i;
	int ret;

	ret = regmap_update_bits(reset->regmap, reset->base + PON_S2_CTL,
				 PON_S2_RESET_ENABLE, 0);
	if (ret)
		return ret;
	usleep_range(100, 120);

	for (i = 0; i < ARRAY_SIZE(pon_reset_masks); i++) {
		ret = regmap_update_bits(reset->regmap, reset->base + i,
					 pon_reset_masks[i], values[i]);
		if (ret)
			return ret;
	}
	return 0;
}

static void pmk8350_pon_restore_reset(void *data)
{
	struct pon_reset_config *reset = data;
	int ret;

	ret = pmk8350_pon_write_reset(reset, reset->original);
	if (ret)
		dev_err(reset->dev, "Failed to restore PON reset configuration: %d\n", ret);
}

static int pmk8350_pon_init_reset(struct platform_device *pdev,
				 struct pm8916_pon *pon, const char *property,
				 const char *irq_name, unsigned int offset)
{
	struct device *dev = &pdev->dev;
	struct pon_reset_config *reset;
	unsigned int values[4], request[3], subtype, i;
	int irq, ret;

	if (!of_property_present(dev->of_node, property))
		return 0;

	if (of_property_count_u32_elems(dev->of_node, property) != ARRAY_SIZE(request))
		return -EINVAL;
	ret = of_property_read_u32_array(dev->of_node, property, request, ARRAY_SIZE(request));
	if (ret)
		return ret;
	if (request[0] > pon_s1_delays_ms[ARRAY_SIZE(pon_s1_delays_ms) - 1] ||
	    request[1] > PON_S2_MAX_MS ||
	    (request[2] != PON_RESET_WARM && request[2] != PON_RESET_HARD))
		return -EINVAL;

	ret = regmap_read(pon->regmap, pon->baseaddr + PON_SUBTYPE, &subtype);
	if (ret)
		return ret;
	if (subtype != PON_SUBTYPE_GEN3_HLOS)
		return -ENODEV;

	irq = platform_get_irq_byname(pdev, irq_name);
	if (irq < 0)
		return irq;
	ret = devm_request_irq(dev, irq, pmk8350_pon_bark_irq, IRQF_TRIGGER_RISING,
			       irq_name, pon);
	if (ret)
		return ret;

	reset = devm_kzalloc(dev, sizeof(*reset), GFP_KERNEL);
	if (!reset)
		return -ENOMEM;
	reset->regmap = pon->regmap;
	reset->dev = dev;
	reset->base = pon->baseaddr + offset;
	for (i = 0; i < ARRAY_SIZE(reset->original); i++) {
		ret = regmap_read(reset->regmap, reset->base + i, &reset->original[i]);
		if (ret)
			return ret;
	}

	ret = devm_add_action(dev, pmk8350_pon_restore_reset, reset);
	if (ret)
		return ret;

	for (i = 0; request[0] > pon_s1_delays_ms[i]; i++)
		;
	values[0] = i;
	values[PON_S2_TIMER] = ilog2(request[1] / 10 + 1);
	values[PON_S2_TYPE] = request[2];
	values[PON_S2_CTL] = PON_S2_RESET_ENABLE;

	return pmk8350_pon_write_reset(reset, values);
}

static int pm8916_pon_probe(struct platform_device *pdev)
{
	struct pm8916_pon *pon;
	long reason_shift;
	int error;

	pon = devm_kzalloc(&pdev->dev, sizeof(*pon), GFP_KERNEL);
	if (!pon)
		return -ENOMEM;

	pon->dev = &pdev->dev;

	pon->regmap = dev_get_regmap(pdev->dev.parent, NULL);
	if (!pon->regmap) {
		dev_err(&pdev->dev, "failed to locate regmap\n");
		return -ENODEV;
	}

	error = of_property_read_u32(pdev->dev.of_node, "reg",
				     &pon->baseaddr);
	if (error)
		return error;

	reason_shift = (long)of_device_get_match_data(&pdev->dev);

	if (reason_shift != NO_REASON_SHIFT) {
		pon->reboot_mode.dev = &pdev->dev;
		pon->reason_shift = reason_shift;
		pon->reboot_mode.write = pm8916_reboot_mode_write;
		error = devm_reboot_mode_register(&pdev->dev, &pon->reboot_mode);
		if (error) {
			dev_err(&pdev->dev, "can't register reboot mode\n");
			return error;
		}
	}

	if (of_device_is_compatible(pdev->dev.of_node, "qcom,pmk8350-pon")) {
		error = pmk8350_pon_init_reset(pdev, pon, "qcom,kpdpwr-reset",
					       "kpdpwr-bark", PON_KPDPWR_S1_TIMER);
		if (error)
			return dev_err_probe(&pdev->dev, error, "Failed to configure power-key reset\n");

		error = pmk8350_pon_init_reset(pdev, pon, "qcom,kpdpwr-resin-reset",
					       "kpdpwr-resin-bark", PON_KPDPWR_RESIN_S1_TIMER);
		if (error)
			return dev_err_probe(&pdev->dev, error, "Failed to configure combined-key reset\n");
	}

	platform_set_drvdata(pdev, pon);

	return devm_of_platform_populate(&pdev->dev);
}

static const struct of_device_id pm8916_pon_id_table[] = {
	{ .compatible = "qcom,pm8916-pon", .data = (void *)GEN1_REASON_SHIFT },
	{ .compatible = "qcom,pm8941-pon", .data = (void *)NO_REASON_SHIFT },
	{ .compatible = "qcom,pms405-pon", .data = (void *)GEN1_REASON_SHIFT },
	{ .compatible = "qcom,pm8998-pon", .data = (void *)GEN2_REASON_SHIFT },
	{ .compatible = "qcom,pmk8350-pon", .data = (void *)GEN2_REASON_SHIFT },
	{ }
};
MODULE_DEVICE_TABLE(of, pm8916_pon_id_table);

static struct platform_driver pm8916_pon_driver = {
	.probe = pm8916_pon_probe,
	.driver = {
		.name = "pm8916-pon",
		.of_match_table = pm8916_pon_id_table,
	},
};
module_platform_driver(pm8916_pon_driver);

MODULE_DESCRIPTION("pm8916 Power On driver");
MODULE_LICENSE("GPL v2");
