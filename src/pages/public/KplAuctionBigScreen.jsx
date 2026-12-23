import { useEffect } from "react";
import { supabase } from "../../lib/supabaseClient";
import auctionHtml from "../../assets/kpl-auction.html?raw";
import bigScreenCss from "../../assets/kpl-big-screen.css?inline";
import "../../styles/kpl-big-screen.css";

const screenHtml = auctionHtml.replace("</head>", `<style>${bigScreenCss}</style></head>`);

export default function KplAuctionBigScreen() {
  useEffect(() => {
    window.kplAuctionSupabase = supabase;
    window.dispatchEvent(new Event("kpl-auction-supabase-ready"));
    document.body.classList.add("kpl-big-screen-body");
    return () => {
      window.kplAuctionCleanup?.();
      delete window.kplAuctionCleanup;
      document.body.classList.remove("kpl-big-screen-body");
      delete window.kplAuctionSupabase;
    };
  }, []);
  return <main className="kpl-big-screen"><iframe title="KPL Auction big screen" srcDoc={screenHtml} /></main>;
}
