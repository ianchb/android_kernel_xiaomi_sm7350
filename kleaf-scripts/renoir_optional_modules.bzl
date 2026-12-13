# SPDX-License-Identifier: GPL-2.0-only

# Generic peripheral and userspace interfaces retained for Renoir.
def register_modules(registry):
    registry.register(
        name = "drivers/i2c/i2c-dev",
        out = "i2c-dev.ko",
        config = "CONFIG_I2C_CHARDEV",
        srcs = ["drivers/i2c/i2c-dev.c"],
        deps = [],
    )
    registry.register(
        name = "drivers/spi/spidev",
        out = "spidev.ko",
        config = "CONFIG_SPI_SPIDEV",
        srcs = ["drivers/spi/spidev.c"],
        deps = [],
    )
    registry.register(
        name = "drivers/net/phy/microchip",
        out = "microchip.ko",
        config = "CONFIG_MICROCHIP_PHY",
        srcs = ["drivers/net/phy/microchip.c"],
        deps = [],
    )
    registry.register(
        name = "drivers/net/usb/lan78xx",
        out = "lan78xx.ko",
        config = "CONFIG_USB_LAN78XX",
        srcs = ["drivers/net/usb/lan78xx.c", "drivers/net/usb/lan78xx.h"],
        deps = [],
    )
