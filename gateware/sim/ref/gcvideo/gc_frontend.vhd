----------------------------------------------------------------------------------
-- Diamond GCVideo front end
--
-- Derived from GCVideo Lite toplevel_withrgb.vhd
-- Copyright (C) 2014-2015, Ingo Korb <ingo@akana.de>, BSD 2-clause (see
-- gcdv_decoder.vhd for the full license text).
--
-- Wraps the GCVideo digital-video decoder and (optional) line doubler and
-- exports the result as a plain std_logic YCbCr 4:2:2 pixel stream with a
-- clock enable, so it can be consumed from Verilog.
--
-- Everything here runs on the rising edge of VClock (the pads themselves are
-- sampled on the falling edge inside gcdv_decoder). pix_ce pulses once per
-- output pixel: every 2 VClock cycles for 30 kHz-class modes (480p, 576p,
-- 720p, ...) and also every 2 cycles for line-doubled 15 kHz modes.
--
-- Colour conversion is deliberately NOT done here: the line buffer stores
-- 4:2:2 (17 bits/pixel) and the 4:2:2 -> RGB conversion runs after the line
-- buffer at one pixel per clock in the DVI pixel clock domain.
----------------------------------------------------------------------------------

library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.NUMERIC_STD.ALL;

use work.component_defs.all;
use work.video_defs.all;

entity gc_frontend is
  generic (
    -- line-double 15 kHz modes (240p/480i/288p/576i) to 31 kHz
    EnableLinedoubler : boolean := true
  );
  port (
    VClock   : in  std_logic;
    VData    : in  std_logic_vector(7 downto 0);
    CSel     : in  std_logic;

    -- pixel stream, rising edge of VClock, valid when pix_ce = '1'
    pix_ce        : out std_logic;
    pix_y         : out std_logic_vector(7 downto 0);
    pix_c         : out std_logic_vector(7 downto 0); -- Cb when pix_is_cb, else Cr
    pix_is_cb     : out std_logic;
    pix_de        : out std_logic; -- active video (not GCVideo "Blanking")
    pix_hsync     : out std_logic; -- active high
    pix_vsync     : out std_logic; -- active high

    -- mode flags from the VI flag byte (not pixel exact)
    is_progressive: out std_logic;
    is_30khz      : out std_logic;
    is_pal        : out std_logic
  );
end gc_frontend;

architecture Behavioral of gc_frontend is
  signal video_422       : VideoYCbCr;
  signal video_ld        : VideoYCbCr;
  signal pixel_clk_en    : boolean;
  signal pixel_clk_en_2x : boolean;
  signal pixel_clk_en_ld : boolean;
  signal current_is_cb   : boolean;
  signal current_is_cb_ld: boolean;

  function b2sl(b: boolean) return std_logic is
  begin
    if b then
      return '1';
    else
      return '0';
    end if;
  end function;
begin

  Inst_GCVideo: gcdv_decoder PORT MAP (
    VClock       => VClock,
    VData        => VData,
    CSel         => CSel,
    PixelClkEn   => pixel_clk_en,
    PixelClkEn2x => pixel_clk_en_2x,
    Video        => video_422,
    CurrentIsCb  => current_is_cb
  );

  -- linedouble 15kHz modes to 30kHz (bypassed internally for 30 kHz input)
  Inst_Linedoubler: Linedoubler PORT MAP (
    PixelClock         => VClock,
    PixelClockEnable   => pixel_clk_en,
    PixelClockEnable2x => pixel_clk_en_2x,
    Enable             => EnableLinedoubler,
    VideoIn            => video_422,
    CurrentIsCbIn      => current_is_cb,
    VideoOut           => video_ld,
    CurrentIsCbOut     => current_is_cb_ld,
    PixelOutEnable     => pixel_clk_en_ld
  );

  -- register the stream; outputs are stable between pix_ce pulses.
  -- 30 kHz-class input bypasses the line doubler here, so the line doubler
  -- logic is only ever used with 15 kHz input, i.e. VClock <= 54 MHz. The
  -- SDC relaxes its paths to 2 VClock cycles (it cannot run at 148.5 MHz).
  process(VClock)
    variable v  : VideoYCbCr;
    variable ce : boolean;
    variable cb : boolean;
  begin
    if rising_edge(VClock) then
      if video_422.Is30kHz or not EnableLinedoubler then
        v  := video_422;
        ce := pixel_clk_en;
        cb := current_is_cb;
      else
        v  := video_ld;
        ce := pixel_clk_en_ld;
        cb := current_is_cb_ld;
      end if;

      pix_ce <= b2sl(ce);

      if ce then
        pix_y     <= std_logic_vector(v.PixelY);
        if cb then
          pix_c   <= std_logic_vector(v.PixelCb);
        else
          pix_c   <= std_logic_vector(v.PixelCr);
        end if;
        pix_is_cb <= b2sl(cb);
        pix_de    <= b2sl(not v.Blanking);
        pix_hsync <= b2sl(v.HSync);
        pix_vsync <= b2sl(v.VSync);
      end if;

      is_progressive <= b2sl(video_422.IsProgressive);
      is_30khz       <= b2sl(video_422.Is30kHz);
      is_pal         <= b2sl(video_422.IsPAL);
    end if;
  end process;

end Behavioral;
