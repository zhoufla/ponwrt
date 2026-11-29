include $(TOPDIR)/rules.mk

PKG_NAME:=airoha-hwqos
PKG_RELEASE:=3
PKG_LICENSE:=GPL-2.0-only
PKG_MAINTAINER:=PonWrt

PKG_FLAGS:=nonshared

include $(INCLUDE_DIR)/package.mk

define Package/airoha-hwqos
  SECTION:=net
  CATEGORY:=Network
  TITLE:=Airoha AN758x PPE + QDMA Hardware QoS
  DEPENDS:=@TARGET_airoha +ucode
endef

define Package/airoha-hwqos/description
Classifies traffic before PPE flow offload and configures strict and
weighted transmit priorities on the Airoha PON uplink.
endef

define Build/Compile
endef

define Package/airoha-hwqos/conffiles
/etc/config/airoha-hwqos
endef

define Package/airoha-hwqos/install
	$(INSTALL_DIR) $(1)/etc/config $(1)/etc/init.d $(1)/usr/libexec
	$(INSTALL_DIR) $(1)/etc/hotplug.d/iface $(1)/usr/libexec/rpcd
	$(INSTALL_CONF) ./files/airoha-hwqos.config $(1)/etc/config/airoha-hwqos
	$(INSTALL_BIN) ./files/airoha-hwqos.init $(1)/etc/init.d/airoha-hwqos
	$(INSTALL_BIN) ./files/airoha-hwqos.uc $(1)/usr/libexec/airoha-hwqos.uc
	$(INSTALL_DATA) ./files/airoha-hwqos.hotplug $(1)/etc/hotplug.d/iface/30-airoha-hwqos
	$(INSTALL_BIN) ./files/airoha-hwqos.rpcd $(1)/usr/libexec/rpcd/luci.airoha-hwqos
endef

$(eval $(call BuildPackage,airoha-hwqos))
