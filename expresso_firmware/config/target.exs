import Config

# Use shoehorn to start the main application. See the shoehorn
# library documentation for more control in ordering how OTP
# applications are started and handling failures.

config :shoehorn, init: [:nerves_runtime, :nerves_pack]

# Erlinit can be configured without a rootfs_overlay. See
# https://github.com/nerves-project/erlinit/ for more information on
# configuring erlinit.

config :nerves,
  erlinit: [
    hostname_pattern: "nerves-%s"
  ]

# Automatically mark firmware validated once startup completes. Without this,
# a freshly-upgraded A/B slot never gets marked valid, and the *next* OTA
# update fails with "It doesn't look like either the A or B partitions are
# active" — fwup's upgrade.a/upgrade.b tasks both require the currently
# running slot to already be validated.
config :nerves_runtime, startup_guard_enabled: true

# Configure the device for SSH IEx prompt access and firmware updates
#
# * See https://hexdocs.pm/nerves_ssh/readme.html for general SSH configuration
# * See https://hexdocs.pm/ssh_subsystem_fwup/readme.html for firmware updates

keys =
  [
    Path.join([System.user_home!(), ".ssh", "id_rsa.pub"]),
    Path.join([System.user_home!(), ".ssh", "id_ecdsa.pub"]),
    Path.join([System.user_home!(), ".ssh", "id_ed25519.pub"])
  ]
  |> Enum.filter(&File.exists?/1)

if keys == [],
  do:
    Mix.raise("""
    No SSH public keys found in ~/.ssh. An ssh authorized key is needed to
    log into the Nerves device and update firmware on it using ssh.
    See your project's config.exs for this error message.
    """)

config :nerves_ssh,
  authorized_keys: Enum.map(keys, &File.read!/1)

# Configure the network using vintage_net
# See https://github.com/nerves-networking/vintage_net for more information

wifi_ssid =
  System.get_env("WIFI_SSID") ||
    Mix.raise("""
    WIFI_SSID environment variable is not set. wlan0 would silently build
    with a non-existent placeholder network otherwise. Set WIFI_SSID and
    WIFI_PSK before building firmware for a target, e.g.:

        export WIFI_SSID="your-network-name"
        export WIFI_PSK="your-network-password"
        mix firmware
    """)

wifi_psk =
  System.get_env("WIFI_PSK") ||
    Mix.raise("""
    WIFI_PSK environment variable is not set. wlan0 would silently build
    with a non-existent placeholder network otherwise. Set WIFI_SSID and
    WIFI_PSK before building firmware for a target, e.g.:

        export WIFI_SSID="your-network-name"
        export WIFI_PSK="your-network-password"
        mix firmware
    """)

config :vintage_net,
  regulatory_domain: "US",
  config: [
    {"usb0", %{type: VintageNetDirect}},
    {"eth0",
     %{
       type: VintageNetEthernet,
       ipv4: %{method: :dhcp}
     }},
    {"wlan0",
     %{
       type: VintageNetWiFi,
       wifi: %{
         key_mgmt: System.get_env("WIFI_KEY_MANAGEMENT", "wpa_psk") |> String.to_atom(),
         ssid: wifi_ssid,
         psk: wifi_psk
       },
       ipv4: %{
         method: :dhcp
       }
     }}
  ]

config :mdns_lite,
  # The `hosts` key specifies what hostnames mdns_lite advertises.  `:hostname`
  # advertises the device's hostname.local. For the official Nerves systems, this
  # is "nerves-<4 digit serial#>.local".  The `"nerves"` host causes mdns_lite
  # to advertise "nerves.local" for convenience. If more than one Nerves device
  # is on the network, it is recommended to delete "nerves" from the list
  # because otherwise any of the devices may respond to nerves.local leading to
  # unpredictable behavior.

  hosts: [:hostname, "expresso"],
  ttl: 120,

  # Advertise the following services over mDNS.
  services: [
    %{
      protocol: "ssh",
      transport: "tcp",
      port: 22
    },
    %{
      protocol: "sftp-ssh",
      transport: "tcp",
      port: 22
    },
    %{
      protocol: "epmd",
      transport: "tcp",
      port: 4369
    }
  ]

config :expresso_firmware,
  heater_module: ExpressoFirmware.GaggiaHeater

# Import target specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
# Uncomment to use target specific configurations

# import_config "#{Mix.target()}.exs"
