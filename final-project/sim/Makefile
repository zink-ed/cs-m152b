# Regression for the whole project. Needs Icarus Verilog 11+ and Python 3;
# the network test also needs gcc and OpenSSL headers (libssl-dev).
#
#   make            run everything (about 3 minutes)
#   make sha engine uart io soc wifi net    run one group

RTL  = ../rtl
CORE = $(RTL)/sha256_core.v $(RTL)/pow_engine.v
TOPU = $(RTL)/top_uart.v $(RTL)/clock_gen.v $(RTL)/frame_ctrl.v $(RTL)/uart.v $(RTL)/board_io.v $(CORE)
TOPS = $(RTL)/soc/top_soc.v $(RTL)/soc/soc.v $(RTL)/soc/spi_master.v $(RTL)/soc/picorv32.v \
       $(RTL)/clock_gen.v $(RTL)/uart.v $(RTL)/board_io.v $(CORE)
IV   = iverilog -g2005 -I.
B    = build

all: sha engine uart io soc wifi net
	@echo "=== all tests passed ==="

$(B):
	mkdir -p $(B)

sha: | $(B)
	cd $(B) && python3 ../gen_sha_vectors.py sha_vectors.hex
	$(IV) -o $(B)/tb_sha256 tb_sha256.v $(RTL)/sha256_core.v
	cd $(B) && vvp -n tb_sha256 > sha.out; grep -E "PASS|FAIL" sha.out; grep -q PASS sha.out

engine: | $(B)
	cd $(B) && python3 ../gen_engine_vectors.py engine_vectors.hex 4
	$(IV) -o $(B)/tb_engine tb_engine.v $(CORE)
	cd $(B) && vvp -n tb_engine > engine.out; grep -E "PASS|FAIL" engine.out; grep -q PASS engine.out

uart: | $(B)
	cd $(B) && python3 ../uart_scenario.py gen script.hex
	$(IV) -o $(B)/tb_top_uart tb_top_uart.v $(TOPU)
	cd $(B) && vvp -n tb_top_uart > /dev/null && python3 ../uart_scenario.py check rx.log > uart.out; rc=$$?; grep -E "PASS|FAIL" uart.out; exit $$rc

io: | $(B)
	iverilog -g2012 -o $(B)/tb_board_io tb_board_io.v $(RTL)/board_io.v
	cd $(B) && vvp -n tb_board_io > io.out; grep -E "PASS|FAIL" io.out; grep -q PASS io.out

../firmware/config.h:
	python3 ../tools/wifi_config.py --ssid TestNet --password "test password"

soc: ../firmware/config.h | $(B)
	$(MAKE) -C ../firmware sim
	mkdir -p $(B)/soc && cp ../firmware/firmware_sim.hex $(B)/soc/
	cd $(B)/soc && python3 ../../uart_scenario.py gen script.hex --firmware
	$(IV) -o $(B)/soc/tb tb_top_soc.v $(TOPS)
	cd $(B)/soc && vvp -n tb > /dev/null && python3 ../../uart_scenario.py check rx.log > soc.out; rc=$$?; grep -E "PASS|FAIL" soc.out; exit $$rc

wifi: ../firmware/config.h | $(B)
	$(MAKE) -C ../firmware firmware.hex
	mkdir -p $(B)/wifi && cp ../firmware/firmware.hex $(B)/wifi/
	cd $(B)/wifi && python3 ../../wifi_absent.py gen script.hex
	$(IV) -o $(B)/wifi/tb tb_soc_wifi_absent.v $(TOPS)
	cd $(B)/wifi && vvp -n tb > /dev/null && python3 ../../wifi_absent.py check rx.log spi.log > wifi.out; rc=$$?; grep -E "PASS|FAIL" wifi.out; exit $$rc

net: ../firmware/config.h | $(B)
	gcc -O1 -g -Wall -fsanitize=address,undefined -DHOST_TEST -I../firmware -o $(B)/net_host_test \
	    net_host_test.c ../firmware/net.c ../firmware/protocol.c -lcrypto
	python3 test_net.py $(B)/net_host_test > $(B)/net.out; rc=$$?; grep -E "PASS|FAIL" $(B)/net.out; exit $$rc

clean:
	rm -rf $(B)

.PHONY: all sha engine uart io soc wifi net clean
