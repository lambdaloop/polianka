CC ?= gcc
CFLAGS ?= -O2 -Wall -Wextra -std=gnu11
OUT := ../../priv/bin/polianka-exec

all: $(OUT)

$(OUT): polianka-exec.c
	@mkdir -p $(dir $(OUT))
	$(CC) $(CFLAGS) -o $@ $<

clean:
	rm -f $(OUT)

.PHONY: all clean
