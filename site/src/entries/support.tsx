import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import { AppProvider } from "../lib/appContext.tsx";
import { SupportPage } from "../pages/SupportPage.tsx";
import "../styles/global.css";

createRoot(document.getElementById("root")!).render(
  <StrictMode>
    <AppProvider>
      <SupportPage />
    </AppProvider>
  </StrictMode>,
);
