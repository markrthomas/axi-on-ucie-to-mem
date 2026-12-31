// -----------------------------------------------------------------------------
// tb_rr : seeded constrained-random AXI4 master for axi_ucie_mem_top.
//
// Uses the SAME scoreboard as dv/sv/tb_axi_ucie_mem.sv (reference word memory;
// every read beat is checked for data, RRESP, RID, RLAST; every write for
// BRESP/BID) -- no new, weaker checker.  Only what that scoreboard already
// checks is randomized: addresses (inside a window), burst type/length, data,
// idle gaps between transactions and beats, and RREADY back-pressure.
//
// Plusargs: +seed=N  +xfers=N  +maxlen=N(0..15)  +gap=N  +bp=PCT  +win=WORDS
//           +burst=MASK (bit0 INCR, bit1 WRAP, bit2 FIXED)
//   opt-in (default 0 => PRNG stream / stimulus bit-identical to before):
//           +strb=PCT   B1: PCT% of W beats get a random byte strobe (0..F,
//                       incl. 0); reference memory is updated per byte lane
//           +outst=K    B2: reads may issue 2..K back-to-back ARs before any R
//                       is accepted (K<=8); checked in order against ref_mem
//           +hold=N     B2: RREADY held low for 0..N cycles before draining
//           +bready=PCT B3: BREADY low PCT% of cycles while a B is awaited
//           +wskew=N    B3: AW and the W beats start after independent random
//                       delays 0..N (W before AW, or AW long before W)
//           +long=PCT   B4: PCT% of transactions are over-long bursts (17..256
//                       beats, read or write); contract (SCAN_ISSUES #1): every
//                       beat/B answered SLVERR, RID/BID/RLAST right, memory
//                       untouched (later reads check ref_mem), no hang
// Own xorshift32 PRNG seeded once from +seed => identical on every simulator.
// Banners: "[RR-TB] PASS ..." / "[RR-TB] ERR <kind>: ..." / "[RR-TB] FAIL ...".
// -----------------------------------------------------------------------------
module tb_rr
  import aou_pkg::*;
;
  localparam int AW = 32, DW = 32, SW = DW/8, IW = 4, MEM_ADDR_W = 16;
  localparam int WORDS = 1 << (MEM_ADDR_W-2);
  localparam logic [2:0] SZ4 = 3'd2;
  localparam logic [1:0] BF = 2'b00, BI = 2'b01, BW = 2'b10;

  logic             ACLK, ARESETn;
  logic [IW-1:0]    AWID;    logic [AW-1:0] AWADDR; logic [7:0] AWLEN;
  logic [2:0]       AWSIZE;  logic [1:0] AWBURST;   logic [2:0] AWPROT;
  logic             AWVALID, AWREADY;
  logic [DW-1:0]    WDATA;   logic [SW-1:0] WSTRB; logic WLAST, WVALID, WREADY;
  logic [IW-1:0]    BID;     logic [1:0] BRESP;    logic BVALID, BREADY;
  logic [IW-1:0]    ARID;    logic [AW-1:0] ARADDR; logic [7:0] ARLEN;
  logic [2:0]       ARSIZE;  logic [1:0] ARBURST;   logic [2:0] ARPROT;
  logic             ARVALID, ARREADY;
  logic [IW-1:0]    RID;     logic [DW-1:0] RDATA;  logic [1:0] RRESP;
  logic             RLAST, RVALID, RREADY;

  axi_ucie_mem_top #(
    .AXI_ADDR_W(AW), .AXI_DATA_W(DW), .AXI_ID_W(IW), .MEM_ADDR_W(MEM_ADDR_W)
  ) dut (
    .ACLK(ACLK), .ARESETn(ARESETn),
    .AWID(AWID), .AWADDR(AWADDR), .AWLEN(AWLEN), .AWSIZE(AWSIZE),
    .AWBURST(AWBURST), .AWPROT(AWPROT), .AWVALID(AWVALID), .AWREADY(AWREADY),
    .WDATA(WDATA), .WSTRB(WSTRB), .WLAST(WLAST), .WVALID(WVALID), .WREADY(WREADY),
    .BID(BID), .BRESP(BRESP), .BVALID(BVALID), .BREADY(BREADY),
    .ARID(ARID), .ARADDR(ARADDR), .ARLEN(ARLEN), .ARSIZE(ARSIZE),
    .ARBURST(ARBURST), .ARPROT(ARPROT), .ARVALID(ARVALID), .ARREADY(ARREADY),
    .RID(RID), .RDATA(RDATA), .RRESP(RRESP), .RLAST(RLAST),
    .RVALID(RVALID), .RREADY(RREADY)
  );

  initial ACLK = 1'b0;
  always #5 ACLK = ~ACLK;

  logic [DW-1:0] ref_mem [0:WORDS-1];
  int errors, reads, writes;
  int unsigned prng;
  int cfg_xfers, cfg_maxlen, cfg_gap, cfg_bp, cfg_win, cfg_burst;
  int cfg_strb, cfg_outst, cfg_hold, cfg_bready, cfg_wskew, cfg_long;
  int long_w, long_r;

  function automatic int unsigned rnd32();
    prng ^= prng << 13; prng ^= prng >> 17; prng ^= prng << 5;
    return prng;
  endfunction
  function automatic int rnd(input int n);   // 0..n-1
    return (n <= 1) ? 0 : int'(rnd32() % unsigned'(n));
  endfunction

  // independent AXI next-beat address (same rule as dv/sv)
  function automatic logic [AW-1:0] nxt_addr(input logic [AW-1:0] a, base,
                                             input logic [1:0] bt,
                                             input logic [7:0] ln);
    logic [AW-1:0] tot, low;
    begin
      case (bt)
        BF:      nxt_addr = a;
        BW: begin
          tot = ({24'b0, ln} + 1) << 2;
          low = base & ~(tot - 1);
          nxt_addr = ((a + 4) == (low + tot)) ? low : (a + 4);
        end
        default: nxt_addr = a + 4;
      endcase
    end
  endfunction

  task automatic idle(input int n);
    repeat (n) @(negedge ACLK);
  endtask

  // W channel for one burst (shared by wburst / wburst_skew)
  task automatic wbeats(input logic [AW-1:0] addr, input logic [7:0] len,
                        input logic [1:0] bt);
    logic [AW-1:0] a;
    logic [DW-1:0] d;
    logic [SW-1:0] st;
    int k;
    begin
      a = addr;
      for (k = 0; k <= len; k++) begin
        if (cfg_gap > 0 && rnd(4) == 0) idle(rnd(cfg_gap + 1));   // W-channel gap
        @(negedge ACLK);
        d = rnd32();
        st = {SW{1'b1}};
        if (cfg_strb > 0 && rnd(100) < cfg_strb) st = SW'(rnd(1 << SW));
        WDATA = d; WSTRB = st;
        WLAST = (k == int'(len)); WVALID = 1'b1;
        @(posedge ACLK); while (!WREADY) @(posedge ACLK);
        for (int b = 0; b < SW; b++)       // byte-strobe reference model
          if (st[b]) ref_mem[a[MEM_ADDR_W-1:2]][b*8 +: 8] = d[b*8 +: 8];
        a = nxt_addr(a, addr, bt, len);
        @(negedge ACLK); WVALID = 1'b0; WLAST = 1'b0;
      end
    end
  endtask

  // wait for B (optionally with random BREADY back-pressure) and check it
  task automatic wresp(input logic [IW-1:0] id, input logic [1:0] exp_resp);
    bit got;
    int t;
    begin
      if (cfg_bready > 0) begin                 // B3: random BREADY stalls
        got = 1'b0; t = 0;       // already at a negedge: BREADY is set before the first B sample
        while (!got && t < 20000) begin
          BREADY = (rnd(100) >= cfg_bready);
          @(posedge ACLK);
          got = BVALID && BREADY;
          if (!got) begin @(negedge ACLK); t++; end
        end
        if (!got) begin errors++; $display("[RR-TB] ERR b-hang: id %0d exp resp %b", id, exp_resp); end
      end else begin
        @(posedge ACLK); while (!BVALID) @(posedge ACLK);
      end
      writes++;
      if (BRESP !== exp_resp) begin errors++; $display("[RR-TB] ERR bad-bresp: BRESP=%b exp %b", BRESP, exp_resp); end
      if (BID   !== id)    begin errors++; $display("[RR-TB] ERR bid-mismatch: got %0d exp %0d", BID, id); end
      if (cfg_bready > 0) begin @(negedge ACLK); BREADY = 1'b1; end
    end
  endtask

  task automatic wburst(input logic [IW-1:0] id, input logic [AW-1:0] addr,
                        input logic [7:0] len, input logic [1:0] bt);
    begin
      @(negedge ACLK);
      AWID = id; AWADDR = addr; AWLEN = len; AWSIZE = SZ4; AWBURST = bt;
      AWPROT = 3'b000; AWVALID = 1'b1;
      @(posedge ACLK); while (!AWREADY) @(posedge ACLK);
      @(negedge ACLK); AWVALID = 1'b0;
      wbeats(addr, len, bt);
      wresp(id, 2'b00);
    end
  endtask

  // B3: AW and W start after independent random delays (W may lead AW)
  task automatic wburst_skew(input logic [IW-1:0] id, input logic [AW-1:0] addr,
                             input logic [7:0] len, input logic [1:0] bt);
    int da, dw;
    begin
      da = rnd(cfg_wskew + 1); dw = rnd(cfg_wskew + 1);
      fork
        begin
          idle(da);
          @(negedge ACLK);
          AWID = id; AWADDR = addr; AWLEN = len; AWSIZE = SZ4; AWBURST = bt;
          AWPROT = 3'b000; AWVALID = 1'b1;
          @(posedge ACLK); while (!AWREADY) @(posedge ACLK);
          @(negedge ACLK); AWVALID = 1'b0;
        end
        begin
          idle(dw);
          wbeats(addr, len, bt);
        end
      join
      wresp(id, 2'b00);
    end
  endtask

  // B4: over-long write (len+1 > 16 beats) -> SLVERR, memory untouched
  task automatic wlong(input logic [IW-1:0] id, input logic [AW-1:0] addr,
                       input logic [7:0] len);
    int k, t;
    begin
      @(negedge ACLK);
      AWID = id; AWADDR = addr; AWLEN = len; AWSIZE = SZ4; AWBURST = BI;
      AWPROT = 3'b000; AWVALID = 1'b1;
      t = 0; @(posedge ACLK);
      while (!AWREADY && t < 20000) begin @(posedge ACLK); t++; end
      if (t >= 20000) begin errors++; $display("[RR-TB] ERR long-hang: AWREADY"); end
      @(negedge ACLK); AWVALID = 1'b0;
      for (k = 0; k <= len; k++) begin
        if (cfg_gap > 0 && rnd(4) == 0) idle(rnd(cfg_gap + 1));
        @(negedge ACLK);
        WDATA = rnd32(); WSTRB = {SW{1'b1}};       // ref_mem NOT updated
        WLAST = (k == int'(len)); WVALID = 1'b1;
        t = 0; @(posedge ACLK);
        while (!WREADY && t < 20000) begin @(posedge ACLK); t++; end
        if (t >= 20000) begin errors++; $display("[RR-TB] ERR long-hang: WREADY"); break; end
        @(negedge ACLK); WVALID = 1'b0; WLAST = 1'b0;
      end
      WVALID = 1'b0; WLAST = 1'b0;
      wresp(id, 2'b10);
      long_w++;
    end
  endtask

  // B4: over-long read -> len+1 beats, each RRESP=SLVERR, RLAST on the last
  task automatic rlong(input logic [IW-1:0] id, input logic [AW-1:0] addr,
                       input logic [7:0] len);
    int k, t;
    bit got;
    begin
      @(negedge ACLK);
      ARID = id; ARADDR = addr; ARLEN = len; ARSIZE = SZ4; ARBURST = BI;
      ARPROT = 3'b000; ARVALID = 1'b1;
      t = 0; @(posedge ACLK);
      while (!ARREADY && t < 20000) begin @(posedge ACLK); t++; end
      if (t >= 20000) begin errors++; $display("[RR-TB] ERR long-hang: ARREADY"); end
      @(negedge ACLK); ARVALID = 1'b0;
      for (k = 0; k <= len; k++) begin
        got = 1'b0; t = 0;
        while (!got && t < 20000) begin
          RREADY = (rnd(100) >= cfg_bp);
          @(posedge ACLK);
          got = RVALID && RREADY;
          if (!got) begin @(negedge ACLK); t++; end
        end
        if (!got) begin errors++; $display("[RR-TB] ERR long-hang: RVALID beat %0d", k); break; end
        reads++;
        if (RRESP !== 2'b10) begin errors++; $display("[RR-TB] ERR long-bad-rresp: beat %0d RRESP=%b exp SLVERR", k, RRESP); end
        if (RID   !== id)    begin errors++; $display("[RR-TB] ERR rid-mismatch: got %0d exp %0d", RID, id); end
        if (RLAST !== (k == int'(len))) begin
          errors++; $display("[RR-TB] ERR rlast-mismatch: beat %0d of %0d", k, int'(len)+1);
        end
        @(negedge ACLK);
      end
      RREADY = 1'b1;
      long_r++;
    end
  endtask

  task automatic rburst(input logic [IW-1:0] id, input logic [AW-1:0] addr,
                        input logic [7:0] len, input logic [1:0] bt);
    logic [AW-1:0] a;
    int k;
    bit got;
    begin
      @(negedge ACLK);
      ARID = id; ARADDR = addr; ARLEN = len; ARSIZE = SZ4; ARBURST = bt;
      ARPROT = 3'b000; ARVALID = 1'b1;
      @(posedge ACLK); while (!ARREADY) @(posedge ACLK);
      @(negedge ACLK); ARVALID = 1'b0;
      rbeats(id, addr, len, bt);
    end
  endtask

  // R-channel drain + check for one burst (shared by rburst / rmulti)
  task automatic rbeats(input logic [IW-1:0] id, input logic [AW-1:0] addr,
                        input logic [7:0] len, input logic [1:0] bt);
    logic [AW-1:0] a;
    int k;
    bit got;
    begin
      a = addr;
      for (k = 0; k <= len; k++) begin
        got = 1'b0;
        while (!got) begin                       // random RREADY back-pressure
          RREADY = (rnd(100) >= cfg_bp);
          @(posedge ACLK);
          got = RVALID && RREADY;
          if (!got) @(negedge ACLK);
        end
        reads++;
        if (RDATA !== ref_mem[a[MEM_ADDR_W-1:2]]) begin
          errors++;
          $display("[RR-TB] ERR data-mismatch: beat %0d @0x%05h got 0x%08h exp 0x%08h",
                   k, a, RDATA, ref_mem[a[MEM_ADDR_W-1:2]]);
        end
        if (RRESP !== 2'b00) begin errors++; $display("[RR-TB] ERR bad-rresp: RRESP=%b", RRESP); end
        if (RID   !== id)    begin errors++; $display("[RR-TB] ERR rid-mismatch: got %0d exp %0d", RID, id); end
        if (RLAST !== (k == int'(len))) begin
          errors++; $display("[RR-TB] ERR rlast-mismatch: beat %0d of %0d", k, int'(len)+1);
        end
        a = nxt_addr(a, addr, bt, len);
        @(negedge ACLK);
      end
      RREADY = 1'b1;
    end
  endtask

  // B2: several ARs outstanding while RREADY is held low, then drain in order
  task automatic rmulti();
    logic [IW-1:0] mid [8]; logic [AW-1:0] maddr [8];
    logic [7:0] mlen [8];   logic [1:0] mbt [8];
    int cnt, j, hold;
    begin
      cnt = 2 + rnd(cfg_outst - 1);
      for (j = 0; j < cnt; j++) begin
        mid[j] = 4'(rnd(16));
        pick(maddr[j], mlen[j], mbt[j]);
      end
      hold = rnd(cfg_hold + 1);
      RREADY = 1'b0;
      fork
        begin
          for (int q = 0; q < cnt; q++) begin
            @(negedge ACLK);
            ARID = mid[q]; ARADDR = maddr[q]; ARLEN = mlen[q]; ARSIZE = SZ4;
            ARBURST = mbt[q]; ARPROT = 3'b000; ARVALID = 1'b1;
            @(posedge ACLK); while (!ARREADY) @(posedge ACLK);
          end
          @(negedge ACLK); ARVALID = 1'b0;
        end
        begin
          idle(hold);
          for (int q = 0; q < cnt; q++) rbeats(mid[q], maddr[q], mlen[q], mbt[q]);
        end
      join
      RREADY = 1'b1;
    end
  endtask

  // pick a legal burst (never crosses 4KB; WRAP len+1 in {2,4,8,16})
  task automatic pick(output logic [AW-1:0] addr, output logic [7:0] len,
                      output logic [1:0] bt);
    int w, sel, wl, n;
    int opts [3];
    begin
      n = 0;
      if (cfg_burst[0]) opts[n++] = 0;
      if (cfg_burst[1]) opts[n++] = 1;
      if (cfg_burst[2]) opts[n++] = 2;
      sel = opts[rnd(n)];
      w = rnd(cfg_win);
      case (sel)
        1: begin
          bt = BW; wl = 1 << (1 + rnd(4));        // 2,4,8,16 beats
          if (wl - 1 > cfg_maxlen) wl = 2;
          len = 8'(wl - 1);
        end
        2: begin bt = BF; len = 8'(rnd(cfg_maxlen + 1)); end
        default: begin
          bt = BI; len = 8'(rnd(cfg_maxlen + 1));
          if ((w & 1023) + int'(len) + 1 > 1024) w = w & ~1023;
        end
      endcase
      addr = AW'(w) << 2;
    end
  endtask

  logic [AW-1:0] pa; logic [7:0] pl; logic [1:0] pb;
  int seed_v, n, i;
  initial begin
    if (!$value$plusargs("seed=%d", seed_v))       seed_v = 1;
    if (!$value$plusargs("xfers=%d", cfg_xfers))   cfg_xfers = 200;
    if (!$value$plusargs("maxlen=%d", cfg_maxlen)) cfg_maxlen = 15;
    if (!$value$plusargs("gap=%d", cfg_gap))       cfg_gap = 3;
    if (!$value$plusargs("bp=%d", cfg_bp))         cfg_bp = 25;
    if (!$value$plusargs("win=%d", cfg_win))       cfg_win = WORDS - 16;
    if (!$value$plusargs("burst=%d", cfg_burst))   cfg_burst = 7;
    if (!$value$plusargs("strb=%d", cfg_strb))     cfg_strb = 0;
    if (!$value$plusargs("outst=%d", cfg_outst))   cfg_outst = 0;
    if (!$value$plusargs("hold=%d", cfg_hold))     cfg_hold = 0;
    if (!$value$plusargs("bready=%d", cfg_bready)) cfg_bready = 0;
    if (!$value$plusargs("wskew=%d", cfg_wskew))   cfg_wskew = 0;
    if (!$value$plusargs("long=%d", cfg_long))     cfg_long = 0;
    if (cfg_bready > 95) cfg_bready = 95;
    if (cfg_outst > 8) cfg_outst = 8;
    if (cfg_maxlen > 15) cfg_maxlen = 15;
    if (cfg_win > WORDS - 16) cfg_win = WORDS - 16;
    if (cfg_burst == 0) cfg_burst = 1;
    prng = 32'(seed_v) ^ 32'h9E3779B9;
    if (prng == 0) prng = 1;
    repeat (4) void'(rnd32());

    ARESETn = 1'b0;
    AWVALID = 1'b0; WVALID = 1'b0; ARVALID = 1'b0; WLAST = 1'b0;
    AWID = '0; AWADDR = '0; AWLEN = '0; AWSIZE = '0; AWBURST = '0; AWPROT = '0;
    WDATA = '0; WSTRB = '0;
    ARID = '0; ARADDR = '0; ARLEN = '0; ARSIZE = '0; ARBURST = '0; ARPROT = '0;
    BREADY = 1'b1; RREADY = 1'b1;
    errors = 0; reads = 0; writes = 0; long_w = 0; long_r = 0;
    for (i = 0; i < WORDS; i++) ref_mem[i] = '0;
    repeat (3) @(negedge ACLK);
    ARESETn = 1'b1;
    @(negedge ACLK);

    for (n = 0; n < cfg_xfers; n++) begin
      if (cfg_long > 0 && rnd(100) < cfg_long) begin     // B4 over-long burst
        pa = AW'(rnd(cfg_win)) << 2;
        pl = (rnd(4) == 0) ? 8'd255 : 8'(16 + rnd(48));   // 17..64 or 256 beats
        if (rnd(2) == 0) wlong(4'(rnd(16)), pa, pl);
        else             rlong(4'(rnd(16)), pa, pl);
        idle(rnd(cfg_gap + 1));
        continue;
      end
      pick(pa, pl, pb);
      if (rnd(2) == 0) begin
        if (cfg_wskew > 0) wburst_skew(4'(rnd(16)), pa, pl, pb);
        else               wburst(4'(rnd(16)), pa, pl, pb);
      end
      else if (cfg_outst > 1) rmulti();
      else             rburst(4'(rnd(16)), pa, pl, pb);
      idle(rnd(cfg_gap + 1));
    end
    // final sweep: read back a handful of random words
    for (n = 0; n < 8; n++) begin
      pa = AW'(rnd(cfg_win)) << 2;
      rburst(4'(rnd(16)), pa, 8'd0, BI);
    end

    if (cfg_long > 0) $display("[RR-TB] long bursts: %0d writes %0d reads (SLVERR)", long_w, long_r);
    if (errors == 0)
      $display("[RR-TB] PASS: seed=%0d %0d writes %0d read beats, 0 errors, end t=%0t", seed_v, writes, reads, $time);
    else
      $display("[RR-TB] FAIL: seed=%0d %0d errors", seed_v, errors);
    $finish;
  end

  initial begin
    #20000000;
    $display("[RR-TB] ERR timeout: watchdog expired");
    $display("[RR-TB] FAIL: seed=%0d timeout", seed_v);
    $finish;
  end
endmodule
