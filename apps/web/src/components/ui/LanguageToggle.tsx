import React from 'react';
import { Languages } from 'lucide-react';
import { useTranslation, Language } from '../../i18n/useTranslation';

interface LanguageToggleProps {
  className?: string;
  variant?: 'pill' | 'segmented';
}

export const LanguageToggle: React.FC<LanguageToggleProps> = ({
  className = '',
  variant = 'pill',
}) => {
  const { language, setLanguage, toggleLanguage } = useTranslation();

  const handleSelect = (lang: Language) => {
    if (lang === language) return;
    setLanguage(lang);
  };

  if (variant === 'segmented') {
    return (
      <div
        className={`glass-liquid-subtle p-1 rounded-full flex items-center select-none ${className}`}
        role="group"
        aria-label={language === 'bg' ? 'Избор на език' : 'Language selection'}
      >
        <button
          type="button"
          onClick={() => handleSelect('bg')}
          className={`relative min-h-[36px] px-4 py-1.5 rounded-full text-xs font-bold transition cursor-pointer flex items-center justify-center ${
            language === 'bg' ? 'preserve-white' : 'ink-secondary hover:ink-primary'
          }`}
        >
          {language === 'bg' && (
            <span className="absolute inset-0 rounded-full liquid-hero-btn motion-pill-pop" />
          )}
          <span className="relative z-10">Български</span>
        </button>

        <button
          type="button"
          onClick={() => handleSelect('en')}
          className={`relative min-h-[36px] px-4 py-1.5 rounded-full text-xs font-bold transition cursor-pointer flex items-center justify-center ${
            language === 'en' ? 'preserve-white' : 'ink-secondary hover:ink-primary'
          }`}
        >
          {language === 'en' && (
            <span className="absolute inset-0 rounded-full liquid-hero-btn motion-pill-pop" />
          )}
          <span className="relative z-10">English</span>
        </button>
      </div>
    );
  }

  return (
    <button
      type="button"
      onClick={toggleLanguage}
      className={`motion-btn liquid-control-pill min-h-[38px] px-3.5 py-1.5 rounded-full text-cyan-400 text-xs font-bold flex items-center gap-1.5 cursor-pointer select-none ${className}`}
      title={language === 'bg' ? 'Смени езика на English' : 'Switch language to Български'}
      aria-label="Toggle language"
    >
      <Languages className="w-3.5 h-3.5" />
      <span className="tracking-wide font-mono uppercase">{language === 'bg' ? 'BG' : 'EN'}</span>
    </button>
  );
};
