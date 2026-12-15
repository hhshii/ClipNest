import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import { AppProvider } from "../lib/appContext.tsx";
import { TermsPage } from "../pages/TermsPage.tsx";
import "../styles/global.css";

createRoot(document.getElementById("root")!).render(
  <StrictMode>
    <AppProvider>
      <TermsPage />
    </AppProvider>
  </StrictMode>,
);
